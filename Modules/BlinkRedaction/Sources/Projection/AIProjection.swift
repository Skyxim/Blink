import CoreGraphics
import Foundation
import BlinkCore

// MARK: - AI 投影槽位与分块模型

/// AI 投影密度档位：
/// - `rich`：面向端侧小模型（MLX 1.7B/4B、Foundation Models），表格逐行带表头键值，无需数竖线；
/// - `compact`：面向云端大模型，使用标准 Markdown 表格并带列句柄。
public enum AIProjectionDensity: String, Sendable, Hashable {
    case rich
    case compact
}

/// 暴露给 AI 审查的单个可打码槽位（受保护标签与 Tier A 全遮罩槽位绝不分配槽位号）。
public struct AIProjectedSlot: Sendable, Hashable, Identifiable {
    public var id: Int { slotID }
    /// 连续整数槽位号（AI 文本中渲染为 `[#1]`, `[#2]`, ...）。
    public let slotID: Int
    /// 对应的底层图首节点 ID。
    public let headNodeID: GraphNodeID
    /// 文本槽位对应的完整跨行逻辑文本与 `sourceMap`（视觉槽位为 `nil`）。
    public let stitchedSpan: StitchedTextSpan?
    /// 视觉槽位种类与原始检测索引（文本槽位为 `nil`）。
    public let visualKind: VisualNodeKind?
    public let visualDetectionIndex: Int?
    /// 该槽位关联的原始像素框集合（视觉槽位或文本槽位整段反查使用）。
    public let resolvedRegions: [PixelRect]
    /// 文本槽位参考行高（视觉槽位为 0）。
    public let referenceLineHeight: CGFloat
    /// 所属空间分区 ID。
    public let clusterID: Int
    /// 由图关系还原出的治理标签文本与策略。
    public let governingLabelText: String?
    public let governingLabelPolicy: LabelPolicy
    /// 若位于严格二维表格中，记录其列句柄（如 `"c1"`）。
    public let tableColumnHandle: String?
    /// 是否已被快速通道作为 Tier B 预选启用（渲染为 `[#n*]`，允许 AI 通过 `keep` 纠偏）。
    public let isPreSelectedTierB: Bool
    /// 经过本机 Tier A 子片段脱敏后的展示文本（已将 `sk-...` 等替换为 `⟦已遮罩·凭证⟧`）。
    public let maskedDisplayText: String
    /// 该槽位涉及的原始 OCR 行号集合。
    public let lineIndices: [Int]
    /// 空间邻接语境提示（供 Decisions API 逐题判别时识别发言人昵称、会话标题、引用回复前缀等位置角色）。
    public let neighborContextHint: String?

    public init(
        slotID: Int,
        headNodeID: GraphNodeID,
        stitchedSpan: StitchedTextSpan?,
        visualKind: VisualNodeKind?,
        visualDetectionIndex: Int?,
        resolvedRegions: [PixelRect],
        referenceLineHeight: CGFloat,
        clusterID: Int,
        governingLabelText: String?,
        governingLabelPolicy: LabelPolicy,
        tableColumnHandle: String?,
        isPreSelectedTierB: Bool,
        maskedDisplayText: String,
        lineIndices: [Int],
        neighborContextHint: String? = nil
    ) {
        self.slotID = slotID
        self.headNodeID = headNodeID
        self.stitchedSpan = stitchedSpan
        self.visualKind = visualKind
        self.visualDetectionIndex = visualDetectionIndex
        self.resolvedRegions = resolvedRegions
        self.referenceLineHeight = referenceLineHeight
        self.clusterID = clusterID
        self.governingLabelText = governingLabelText
        self.governingLabelPolicy = governingLabelPolicy
        self.tableColumnHandle = tableColumnHandle
        self.isPreSelectedTierB = isPreSelectedTierB
        self.maskedDisplayText = maskedDisplayText
        self.lineIndices = lineIndices
        self.neighborContextHint = neighborContextHint
    }

    public var isVisual: Bool {
        visualKind != nil
    }
}

/// AI 表格列描述（表头永不分配槽位号，列句柄仅映射到数据格 `slotIDs`）。
public struct AIProjectedColumn: Sendable, Hashable {
    public let handle: String
    public let headerText: String
    public let headerPolicy: LabelPolicy
    public let slotIDs: [Int]

    public init(handle: String, headerText: String, headerPolicy: LabelPolicy, slotIDs: [Int]) {
        self.handle = handle
        self.headerText = headerText
        self.headerPolicy = headerPolicy
        self.slotIDs = slotIDs
    }
}

/// 单个按区块切分后的 AI 推理分块。
public struct AIProjectionChunk: Sendable, Hashable {
    public let text: String
    public let slotIDs: [Int]
    public let lineIndices: [Int]

    public init(text: String, slotIDs: [Int], lineIndices: [Int]) {
        self.text = text
        self.slotIDs = slotIDs
        self.lineIndices = lineIndices
    }
}

// MARK: - 上层 B：基于纯图关系还原自然语义文本（AIProjection）

/// 利用 `ScreenTextGraph` 的纯空间分区与最紧边关系，将截图还原为清晰可读的自然 Markdown 文本：
/// - 受保护标签、表头不分配 `[#n]` 编号，仅作语境呈现；
/// - 跨行折断值（`StitchedTextSpan`）缝合为完整单行、仅占 1 个编号；
/// - Tier A 高敏内容脱敏为 `⟦已遮罩·类别⟧`（无编号）；
/// - Tier B 预选内容标为 `[#n*]`，支持 AI 结合整页语境纠偏降级。
public struct AIProjection: Sendable {
    public let density: AIProjectionDensity
    /// 按槽位号索引的全部可打码槽位表（O(1) 反查）。
    public let slotsByID: [Int: AIProjectedSlot]
    /// 底层图首节点到槽位号的反向映射（供邻域漂移修复与关系联动）。
    public let slotIDByHeadNodeID: [GraphNodeID: Int]
    /// 表格列句柄到列描述的映射（如 `"c3"` → 月薪列数据槽位）。
    public let columnsByHandle: [String: AIProjectedColumn]
    /// 完整还原后的自然语义文本（单块场景可直接使用）。
    public let renderedText: String
    /// 按空间分区构建的段落块列表（用于按预算安全切分）。
    public let sections: [RenderedSection]
    /// 已实际进入结构投影或已由本机安全遮罩表示的 OCR 行。
    public let representedLineIndices: Set<Int>
    /// 空间关系投影未覆盖的 OCR 行底稿；模型可据此补看被关系归类遗漏的文本。
    public let rawFallbackText: String?
    /// 当前投影实际暴露给模型的原始后备行号（不含 Tier A 已遮罩行）。
    public let rawFallbackLineIndices: Set<Int>

    /// 是否仍有任何可由模型判断的内容（普通槽位或原始后备行）。
    public var hasDecisionContent: Bool {
        !slotsByID.isEmpty || !rawFallbackLineIndices.isEmpty
    }

    /// 是否包含任何可发送给模型的投影内容（含仅用于语境的标签）。
    public var hasRenderableContent: Bool {
        !sections.isEmpty || !(rawFallbackText?.isEmpty ?? true)
    }

    public struct RenderedSection: Sendable, Hashable {
        public let clusterID: Int
        public let text: String
        public let slotIDs: [Int]
        public let lineIndices: [Int]

        public init(clusterID: Int, text: String, slotIDs: [Int], lineIndices: [Int]) {
            self.clusterID = clusterID
            self.text = text
            self.slotIDs = slotIDs
            self.lineIndices = lineIndices
        }
    }

    // MARK: - 静态系统指令（支持 KV 前缀缓存）

    public static let systemInstructions: String = """
    你是截图隐私审查助手。输入是由截图空间关系还原出的结构化文本：
    - [#12] 表示编号为 12 的可打码内容，编号后紧跟完整原文。
    - 不带编号的文字（字段名、表头、标题、界面按钮）只用于理解关系，绝不能输出。
    - [#12*] 表示本机已预选打码：如确实敏感无需重复输出；如结合语境属于误报，请将 12 写入 keep。
    - ⟦已遮罩·类别⟧ 表示本机已遮罩的高敏内容，忽略即可。

    按「打码要求」找出需要打码的编号，只输出一个合法 JSON 对象（不要输出解释文字或代码块）：
    - 键为英文类别，值为编号整数数组，只写有命中的类别：
      person_name 人名 / phone 电话 / email 邮箱 / address 详细住址 / id_number 证件号 /
      account 银行卡或账号 / money 金额薪资 / credential 密码密钥令牌 /
      internal_host 公网IP或主机 / organization 非公开组织或群名 / face_or_qr 头像人脸二维码 / other 其他
    - 若某编号是一段较长正文且仅其中局部敏感，写入 spans：[{"id":编号,"text":"原文片段","type":类别}]
    - 表格整列数据都敏感时可写 columns：["c3"]（表头永不打码）。
    - 出现「遗漏 OCR 行」区块时，`[#100000+n]` 是未进入结构投影的原始行编号，不是普通槽位。
    - 原始行整行敏感时可把该编号写入对应类别；仅局部敏感时必须写入 spans：[{"id":原始行编号,"text":"原文片段","type":类别}]。
    - 国家、省、州、城市等宏观地名单独出现时不打码；知名公开品牌/软件名默认不打码；仅含街道门牌的完整住址算 address。
    - 聊天软件截图中：左侧会话列表的联系人/群名（通常在时间左侧）、消息气泡上方的发言人姓名/昵称、@提及，以及引用回复或消息预览前缀（如「昵称：内容」）均属于 person_name 或 organization；无论昵称是否像常规真名（如网名、代号、英文/拼音/短语昵称），只要处于发言人或联系人位置就必须打码。
    - IP 地址默认仅对公网 IP 打码；内网/私网 IP（如 192.168.x.x、10.x.x.x、172.16-31.x.x）、回环（127.0.0.1）与公共 DNS 除非用户明确要求否则不打码。
    - 仅当需要取消 [#n*] 误报，或用户明确要求保留某项时，将编号写入 keep。

    示例输入：
    ## 区块 1
    - 姓名：[#1] 李雷
    - 国家：[#2] 中国
    - 平台：[#3*] GitHub
    - [#4] 韩梅梅：[#5] 周五去上海，快递寄到徐汇区漕溪北路 88 号 1203 室
    示例输出：
    {"person_name":[1,4],"spans":[{"id":5,"text":"徐汇区漕溪北路 88 号 1203 室","type":"address"}],"keep":[3]}
    """

    /// 面向 Decisions API（无单独 system 指令通道）的精简判别指引。
    public static let decisionsGuidance: String = """
    判别规则：
    - [#n] 或 [#n*] 为可打码槽位（* 仅表示本机已预选，若确实敏感仍应选对应敏感类别，切勿误选 keep）。
    - 出现「遗漏 OCR 行」区块时，[#100000+n] 是未进入结构投影的原始行编号；整行敏感时仍需按对应敏感类别作答。
    - 聊天截图中：左侧会话列表联系人/群名（位于时间左侧）、消息气泡上方的发言人姓名/昵称、@提及、以及引用回复前缀（如「昵称：消息」）均属于 personName 或 organization，无论昵称是否像常规真名都应打码。
    - 孤立国家/省/城市、知名公开品牌/软件名、时间戳、界面按钮与默认关闭的内网 IP（192.168.x.x / 10.x.x.x / 127.0.0.1）保持 keep。
    """

    /// 构造送入 AI 模型的用户消息。
    public static func formatUserPrompt(
        prompt: ResolvedPrompt,
        chunkText: String,
        allowsExplicitKeepOverride: Bool
    ) -> String {
        var parts: [String] = []
        parts.append("打码要求：\(prompt.presetBody)")
        if let directive = prompt.customDirective, !directive.isEmpty {
            parts.append("额外要求：\(directive)")
        } else {
            parts.append("额外要求：无")
        }
        if allowsExplicitKeepOverride {
            parts.append("提示：用户包含保留要求，可将明确豁免的编号写入 keep。")
        }
        parts.append("截图内容：\n\(chunkText)")
        return parts.joined(separator: "\n")
    }

    /// 构造送入 OpenAI / Gemini Decisions API 的上下文消息（内联精简判别指引）。
    public static func formatDecisionsPrompt(
        prompt: ResolvedPrompt,
        chunkText: String,
        allowsExplicitKeepOverride: Bool
    ) -> String {
        var parts: [String] = []
        parts.append(decisionsGuidance)
        parts.append("打码要求：\(prompt.presetBody)")
        if let directive = prompt.customDirective, !directive.isEmpty {
            parts.append("额外要求：\(directive)")
        } else {
            parts.append("额外要求：无")
        }
        if allowsExplicitKeepOverride {
            parts.append("提示：用户包含保留要求，明确豁免项可选择 keep。")
        }
        parts.append("截图内容：\n\(chunkText)")
        return parts.joined(separator: "\n")
    }

    /// 按最大 Token 预算将投影切分为一个或多个块（尽量保持每个空间分区完整）。
    public func makeChunks(maxTokensPerChunk: Int) -> [AIProjectionChunk] {
        let budget = max(256, maxTokensPerChunk)
        guard !sections.isEmpty || !(rawFallbackText?.isEmpty ?? true) else { return [] }

        if !sections.isEmpty, SemanticChunker.estimateTokenCount(renderedText) <= budget {
            let allSlotIDs = sections.flatMap(\.slotIDs)
            let allLines = representedLineIndices.union(rawFallbackLineIndices).sorted()
            return [AIProjectionChunk(text: renderedText, slotIDs: allSlotIDs, lineIndices: allLines)]
        }

        var chunks: [AIProjectionChunk] = []
        var currentTexts: [String] = []
        var currentSlotIDs: [Int] = []
        var currentLines: Set<Int> = []
        var currentTokens = 0

        func flush() {
            guard !currentTexts.isEmpty else { return }
            chunks.append(
                AIProjectionChunk(
                    text: currentTexts.joined(separator: "\n\n"),
                    slotIDs: currentSlotIDs,
                    lineIndices: currentLines.sorted()
                )
            )
            currentTexts.removeAll()
            currentSlotIDs.removeAll()
            currentLines.removeAll()
            currentTokens = 0
        }

        for section in sections {
            let secTokens = SemanticChunker.estimateTokenCount(section.text)
            if !currentTexts.isEmpty, currentTokens + secTokens > budget {
                flush()
            }
            if secTokens <= budget {
                currentTexts.append(section.text)
                currentSlotIDs.append(contentsOf: section.slotIDs)
                currentLines.formUnion(section.lineIndices)
                currentTokens += secTokens
            } else {
                // 超大单个分区按行切分，尽量不丢槽位。
                let lines = section.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                var headerPrefix = lines.first?.hasPrefix("## ") == true ? lines[0] : "## 区块 \(section.clusterID)"
                var subLines: [String] = [headerPrefix]
                var subTokens = SemanticChunker.estimateTokenCount(headerPrefix)

                for rawLine in lines.dropFirst(lines.first?.hasPrefix("## ") == true ? 1 : 0) {
                    let lineTokens = SemanticChunker.estimateTokenCount(rawLine)
                    if subLines.count > 1, subTokens + lineTokens > budget {
                        let subText = subLines.joined(separator: "\n")
                        let extractedIDs = extractSlotIDs(from: subText)
                        let subLineIndices = extractedIDs.flatMap { slotsByID[$0]?.lineIndices ?? [] }
                        chunks.append(
                            AIProjectionChunk(
                                text: subText,
                                slotIDs: extractedIDs,
                                lineIndices: Array(Set(subLineIndices)).sorted()
                            )
                        )
                        headerPrefix = "## 区块 \(section.clusterID)（续）"
                        subLines = [headerPrefix, rawLine]
                        subTokens = SemanticChunker.estimateTokenCount(headerPrefix) + lineTokens
                    } else {
                        subLines.append(rawLine)
                        subTokens += lineTokens
                    }
                }
                if subLines.count > 1 {
                    let subText = subLines.joined(separator: "\n")
                    let extractedIDs = extractSlotIDs(from: subText)
                    let subLineIndices = extractedIDs.flatMap { slotsByID[$0]?.lineIndices ?? [] }
                    chunks.append(
                        AIProjectionChunk(
                            text: subText,
                            slotIDs: extractedIDs,
                            lineIndices: Array(Set(subLineIndices)).sorted()
                        )
                    )
                }
            }
        }
        flush()
        if let rawFallbackText, !rawFallbackText.isEmpty {
            appendRawFallbackChunks(rawFallbackText, budget: budget, into: &chunks)
        }
        return chunks
    }

    private func appendRawFallbackChunks(
        _ rawText: String,
        budget: Int,
        into chunks: inout [AIProjectionChunk]
    ) {
        let lines = rawText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return }

        var current: [String] = [AIInputCompletenessValidator.rawFallbackSectionTitle]
        var currentTokens = SemanticChunker.estimateTokenCount(AIInputCompletenessValidator.rawFallbackSectionTitle)

        func flush() {
            guard current.count > 1 else { return }
            let text = current.joined(separator: "\n")
            let lineIndices = current.dropFirst().compactMap { line in
                Self.extractLeadingLineID(line).flatMap(AIInputCompletenessValidator.lineIndex(forRawLineID:))
            }.sorted()
            chunks.append(AIProjectionChunk(text: text, slotIDs: [], lineIndices: lineIndices))
            current = [AIInputCompletenessValidator.rawFallbackSectionTitle]
            currentTokens = SemanticChunker.estimateTokenCount(AIInputCompletenessValidator.rawFallbackSectionTitle)
        }

        for line in lines {
            let tokens = SemanticChunker.estimateTokenCount(line)
            if current.count > 1, currentTokens + tokens > budget {
                flush()
            }
            if tokens > budget {
                // 超长单行按字符窗口拆分，避免原始底稿本身被截断。
                let rawLineID = Self.extractLeadingLineID(line)
                let index = rawLineID.flatMap(AIInputCompletenessValidator.lineIndex(forRawLineID:)) ?? -1
                let content = Self.stripLeadingLineID(line)
                let segments = SemanticChunker.splitOversizedLine(
                    NumberedLine(index: max(0, index), text: content),
                    maxTokens: budget
                )
                for segment in segments {
                    chunks.append(
                        AIProjectionChunk(
                            text: "[#\(rawLineID ?? AIInputCompletenessValidator.rawLineID(for: segment.index))] \(segment.text)",
                            slotIDs: [],
                            lineIndices: index >= 0 ? [index] : []
                        )
                    )
                }
            } else {
                current.append(line)
                currentTokens += tokens
            }
        }
        flush()
    }

    private static func extractLeadingLineID(_ line: String) -> Int? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[#"),
              let contentStart = trimmed.index(trimmed.startIndex, offsetBy: 2, limitedBy: trimmed.endIndex),
              let closing = trimmed.firstIndex(of: "]"),
              closing > contentStart
        else {
            return nil
        }
        return Int(trimmed[contentStart ..< closing])
    }

    private static func stripLeadingLineID(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[#"),
              let closing = trimmed.firstIndex(of: "]")
        else {
            return trimmed
        }
        return String(trimmed[trimmed.index(after: closing)...]).trimmingCharacters(in: .whitespaces)
    }

    /// 为 Decisions API 生成带图关系语境的单槽位问题描述。
    public func questionContextDescription(for slot: AIProjectedSlot) -> String {
        if let kind = slot.visualKind {
            return kind == .barcode ? "视觉目标：二维码或条码" : "视觉目标：人脸或头像"
        }
        if let colHandle = slot.tableColumnHandle, let col = columnsByHandle[colHandle] {
            return "表格『\(col.headerText)』列的值『\(slot.maskedDisplayText)』"
        }
        if let label = slot.governingLabelText, !label.isEmpty {
            return "字段『\(label)』的值『\(slot.maskedDisplayText)』"
        }
        if let hint = slot.neighborContextHint, !hint.isEmpty {
            return hint
        }
        return "文本内容『\(slot.maskedDisplayText)』"
    }

    // MARK: - 投影构建入口

    public static func build(
        graph: ScreenTextGraph,
        ruleResult: RuleProjectionResult,
        ocrLines: [OCRLine],
        visualDetections: [VisualDetection],
        density: AIProjectionDensity = .compact,
        activeFastSuggestionIDs: Set<SuggestionID>? = nil,
        includeRawFallbackWhenIncomplete: Bool = true
    ) -> AIProjection {
        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })

        // 建立 Tier A 命中按行索引，用于对槽位内部局部高敏片段替换为 ⟦已遮罩·类别⟧。
        let tierAByLine = Dictionary(grouping: ruleResult.tierAMatches.flatMap { match in
            match.spans.map { (span: $0, category: match.category) }
        }, by: \.span.lineIndex)

        // 建立表格单元格首节点到列句柄的映射。
        var colHandleByHeadID: [GraphNodeID: String] = [:]
        var tableHeaderSet: Set<GraphNodeID> = []
        for col in ruleResult.tableColumns {
            tableHeaderSet.insert(col.headerNodeID)
            for cellID in col.cellHeadNodeIDs {
                let headID = ruleResult.annotationsByNodeID[cellID]?.stitchedHeadID ?? cellID
                colHandleByHeadID[headID] = col.handle
            }
        }

        // 建立「标签节点 → 绑定的值首节点」映射，供渲染 `- 标签：[#n] 值`。
        var boundTargetByLabelID: [GraphNodeID: GraphNodeID] = [:]
        var boundLabelByTargetHeadID: [GraphNodeID: GraphNodeID] = [:]
        for binding in ruleResult.primaryBindings {
            let targetHead = ruleResult.annotationsByNodeID[binding.targetID]?.stitchedHeadID ?? binding.targetID
            boundTargetByLabelID[binding.sourceID] = targetHead
            boundLabelByTargetHeadID[targetHead] = binding.sourceID
        }

        // 1. 分配连续整数槽位号 [#1], [#2], ...（仅给非受保护标签、非 Tier A 全遮罩的节点分配）。
        var slotsByID: [Int: AIProjectedSlot] = [:]
        var slotIDByHeadNodeID: [GraphNodeID: Int] = [:]
        var nextSlotID = 1

        func allocateSlotIfEligible(for headNodeID: GraphNodeID) -> AIProjectedSlot? {
            if let existingID = slotIDByHeadNodeID[headNodeID] {
                return slotsByID[existingID]
            }
            guard let node = graph.nodes[headNodeID] else { return nil }
            let clusterID = graph.clusterByNodeID[headNodeID] ?? 1

            switch node.kind {
            case let .visual(kind, detectionIndex):
                let slotID = nextSlotID
                nextSlotID += 1
                let region = (detectionIndex < visualDetections.count) ? visualDetections[detectionIndex].region : node.bounds
                let slot = AIProjectedSlot(
                    slotID: slotID,
                    headNodeID: headNodeID,
                    stitchedSpan: nil,
                    visualKind: kind,
                    visualDetectionIndex: detectionIndex,
                    resolvedRegions: [region].filter { !$0.isEmpty },
                    referenceLineHeight: 0,
                    clusterID: clusterID,
                    governingLabelText: nil,
                    governingLabelPolicy: .unknown,
                    tableColumnHandle: nil,
                    isPreSelectedTierB: false,
                    maskedDisplayText: kind == .barcode ? "二维码/条码" : "人脸/头像",
                    lineIndices: []
                )
                slotsByID[slotID] = slot
                slotIDByHeadNodeID[headNodeID] = slotID
                return slot

            case .text:
                let annotation = ruleResult.annotationsByNodeID[headNodeID]
                if annotation?.isProtectedLabel == true { return nil }
                if ruleResult.tierAMaskedHeadIDs.contains(headNodeID) { return nil }
                guard let span = ruleResult.stitchedSpansByHeadID[headNodeID] else { return nil }

                let maskedText = maskTierASubspans(
                    in: span,
                    graph: graph,
                    linesByIndex: linesByIndex,
                    tierAByLine: tierAByLine
                )
                let lineIndices = Array(Set(span.nodeIDs.compactMap { graph.nodes[$0]?.textFragment?.lineIndex })).sorted()
                let regions = span.allPixelRects(in: graph)
                let slotID = nextSlotID
                nextSlotID += 1

                let isPreSelectedTierB: Bool = {
                    guard ruleResult.tierBPreSelectedHeadIDs.contains(headNodeID) else { return false }
                    guard let activeFastSuggestionIDs else { return true }
                    guard let mappedIDs = ruleResult.tierBSuggestionIDsByHeadID[headNodeID], !mappedIDs.isEmpty else {
                        return false
                    }
                    return !mappedIDs.isDisjoint(with: activeFastSuggestionIDs)
                }()
                let neighborHint = (colHandleByHeadID[headNodeID] == nil && (annotation?.governingLabelText?.isEmpty ?? true))
                    ? buildNeighborContextHint(
                        headNodeID: headNodeID,
                        maskedDisplayText: maskedText,
                        graph: graph,
                        ruleResult: ruleResult
                    )
                    : nil

                let slot = AIProjectedSlot(
                    slotID: slotID,
                    headNodeID: headNodeID,
                    stitchedSpan: span,
                    visualKind: nil,
                    visualDetectionIndex: nil,
                    resolvedRegions: regions,
                    referenceLineHeight: node.lineHeight,
                    clusterID: clusterID,
                    governingLabelText: annotation?.governingLabelText,
                    governingLabelPolicy: annotation?.governingLabelPolicy ?? .unknown,
                    tableColumnHandle: colHandleByHeadID[headNodeID],
                    isPreSelectedTierB: isPreSelectedTierB,
                    maskedDisplayText: maskedText,
                    lineIndices: lineIndices,
                    neighborContextHint: neighborHint
                )
                slotsByID[slotID] = slot
                slotIDByHeadNodeID[headNodeID] = slotID
                return slot
            }
        }

        // 按阅读顺序预分配所有槽位，保证编号严格按从上到下、从左到右递增。
        for cluster in graph.clusters {
            for nodeID in cluster.nodeIDs {
                guard let node = graph.nodes[nodeID] else { continue }
                if node.isVisual {
                    _ = allocateSlotIfEligible(for: nodeID)
                } else {
                    let headID = ruleResult.annotationsByNodeID[nodeID]?.stitchedHeadID ?? nodeID
                    if headID == nodeID {
                        _ = allocateSlotIfEligible(for: headID)
                    }
                }
            }
        }

        // 构建列句柄索引（仅映射有槽位号的数据格）。
        var columnsByHandle: [String: AIProjectedColumn] = [:]
        for col in ruleResult.tableColumns {
            let slotIDs = col.cellHeadNodeIDs.compactMap { cellID -> Int? in
                let headID = ruleResult.annotationsByNodeID[cellID]?.stitchedHeadID ?? cellID
                return slotIDByHeadNodeID[headID]
            }
            if !slotIDs.isEmpty {
                columnsByHandle[col.handle] = AIProjectedColumn(
                    handle: col.handle,
                    headerText: col.headerText,
                    headerPolicy: col.headerPolicy,
                    slotIDs: slotIDs
                )
            }
        }

        // 2. 按空间分区还原自然语义 Markdown 文本。
        var sections: [RenderedSection] = []
        var renderedNodeHeads: Set<GraphNodeID> = []
        var representedLineIndices: Set<Int> = []

        func markRepresented(headID: GraphNodeID) {
            if let span = ruleResult.stitchedSpansByHeadID[headID] {
                representedLineIndices.formUnion(
                    span.nodeIDs.compactMap { graph.nodes[$0]?.textFragment?.lineIndex }
                )
                return
            }
            if let lineIndex = graph.nodes[headID]?.textFragment?.lineIndex {
                representedLineIndices.insert(lineIndex)
            }
        }

        for cluster in graph.clusters {
            var linesOut: [String] = ["## 区块 \(cluster.id)"]
            var sectionSlotIDs: [Int] = []
            var sectionLines: Set<Int> = []

            // 检查该分区内是否包含完整表格列组，若包含则集中按表格渲染。
            let clusterNodeSet = Set(cluster.nodeIDs)
            let clusterTables = groupTablesInCluster(
                tableColumns: ruleResult.tableColumns,
                clusterNodeSet: clusterNodeSet,
                graph: graph
            )
            var tableConsumedNodes: Set<GraphNodeID> = []

            for tableGroup in clusterTables {
                let headerTexts = tableGroup.map { "\($0.handle)=\(cleanLabelDisplay($0.headerText))" }.joined(separator: " ")
                let maxRows = tableGroup.map(\.cellHeadNodeIDs.count).max() ?? 0
                linesOut.append("### 表格（列句柄 \(headerTexts)）")

                if density == .compact {
                    let headerRow = "| " + tableGroup.map { "\(cleanLabelDisplay($0.headerText)) (\($0.handle))" }.joined(separator: " | ") + " |"
                    let sepRow = "|" + tableGroup.map { _ in "---" }.joined(separator: "|") + "|"
                    linesOut.append(headerRow)
                    linesOut.append(sepRow)
                    for rowIdx in 0 ..< maxRows {
                        var cells: [String] = []
                        for col in tableGroup {
                            if rowIdx < col.cellHeadNodeIDs.count {
                                let cellID = col.cellHeadNodeIDs[rowIdx]
                                let headID = ruleResult.annotationsByNodeID[cellID]?.stitchedHeadID ?? cellID
                                tableConsumedNodes.insert(headID)
                                markRepresented(headID: headID)
                                cells.append(renderValueToken(
                                    headID: headID,
                                    slotsByID: slotsByID,
                                    slotIDByHeadNodeID: slotIDByHeadNodeID,
                                    ruleResult: ruleResult,
                                    graph: graph,
                                    sectionSlotIDs: &sectionSlotIDs,
                                    sectionLines: &sectionLines
                                ))
                            } else {
                                cells.append("-")
                            }
                        }
                        linesOut.append("| " + cells.joined(separator: " | ") + " |")
                    }
                } else {
                    // rich 档：逐行带表头键值，避免小模型数错 Markdown 竖线。
                    for rowIdx in 0 ..< maxRows {
                        var rowParts: [String] = []
                        for col in tableGroup {
                            guard rowIdx < col.cellHeadNodeIDs.count else { continue }
                            let cellID = col.cellHeadNodeIDs[rowIdx]
                            let headID = ruleResult.annotationsByNodeID[cellID]?.stitchedHeadID ?? cellID
                            tableConsumedNodes.insert(headID)
                            markRepresented(headID: headID)
                            let valStr = renderValueToken(
                                headID: headID,
                                slotsByID: slotsByID,
                                slotIDByHeadNodeID: slotIDByHeadNodeID,
                                ruleResult: ruleResult,
                                graph: graph,
                                sectionSlotIDs: &sectionSlotIDs,
                                sectionLines: &sectionLines
                            )
                            rowParts.append("\(cleanLabelDisplay(col.headerText)) \(valStr)")
                        }
                        if !rowParts.isEmpty {
                            linesOut.append("- 第 \(rowIdx + 1) 行：\(rowParts.joined(separator: "；"))")
                        }
                    }
                }

                for col in tableGroup {
                    tableConsumedNodes.insert(col.headerNodeID)
                    markRepresented(headID: col.headerNodeID)
                }
            }

            // 按视觉行遍历该分区剩余节点：高置信主从绑定渲染为 `- 标签：[#n] 完整值`，其余按自然行保真输出。
            var remainingByRow: [Int: [GraphNodeID]] = [:]
            for nodeID in cluster.nodeIDs {
                let headID = ruleResult.annotationsByNodeID[nodeID]?.stitchedHeadID ?? nodeID
                if tableConsumedNodes.contains(nodeID) || tableConsumedNodes.contains(headID) { continue }
                if nodeID != headID { continue }
                let row = graph.visualRowByNodeID[nodeID] ?? 0
                remainingByRow[row, default: []].append(nodeID)
            }

            for row in remainingByRow.keys.sorted() {
                let rowNodes = remainingByRow[row] ?? []
                var rowPlainTokens: [String] = []

                for nodeID in rowNodes {
                    guard !renderedNodeHeads.contains(nodeID) else { continue }

                    // 情形 1：该节点是有明确绑定值的表单标签 → 还原为 `- 标签：[#n] 完整值`。
                    if let targetHeadID = boundTargetByLabelID[nodeID],
                       !tableConsumedNodes.contains(targetHeadID),
                       !renderedNodeHeads.contains(targetHeadID)
                    {
                        renderedNodeHeads.insert(nodeID)
                        renderedNodeHeads.insert(targetHeadID)
                        markRepresented(headID: nodeID)
                        markRepresented(headID: targetHeadID)
                        let labelTitle = cleanLabelDisplay(graph.nodes[nodeID]?.text ?? "")
                        let valueToken = renderValueToken(
                            headID: targetHeadID,
                            slotsByID: slotsByID,
                            slotIDByHeadNodeID: slotIDByHeadNodeID,
                            ruleResult: ruleResult,
                            graph: graph,
                            sectionSlotIDs: &sectionSlotIDs,
                            sectionLines: &sectionLines
                        )
                        if !rowPlainTokens.isEmpty {
                            linesOut.append(rowPlainTokens.joined(separator: " · "))
                            rowPlainTokens.removeAll()
                        }
                        linesOut.append("- \(labelTitle)：\(valueToken)")
                        continue
                    }

                    // 情形 2：该节点是被上方标签绑定的值，跳过待标签行已渲染（若标签在前面已渲染则上面 guard 已跳过）。
                    if let govLabelID = boundLabelByTargetHeadID[nodeID],
                       !renderedNodeHeads.contains(govLabelID),
                       clusterNodeSet.contains(govLabelID)
                    {
                        continue
                    }

                    renderedNodeHeads.insert(nodeID)
                    markRepresented(headID: nodeID)

                    // 情形 3：视觉节点（人脸/头像/二维码）。
                    if let node = graph.nodes[nodeID], node.isVisual {
                        if let slotID = slotIDByHeadNodeID[nodeID], let slot = slotsByID[slotID] {
                            sectionSlotIDs.append(slotID)
                            let tag = slot.visualKind == .barcode ? "二维码" : "头像/人脸"
                            rowPlainTokens.append("\(tag) [#\(slotID)]")
                        }
                        continue
                    }

                    // 情形 4：受保护的独立标签或控件，无编号保真作为语境文本。
                    if ruleResult.annotationsByNodeID[nodeID]?.isProtectedLabel == true {
                        if let text = graph.nodes[nodeID]?.text, !text.isEmpty {
                            rowPlainTokens.append(text)
                        }
                        continue
                    }

                    // 情形 5：普通正文 / 聊天消息 / 歧义区未绑定节点（保真输出 + 编号）。
                    let token = renderValueToken(
                        headID: nodeID,
                        slotsByID: slotsByID,
                        slotIDByHeadNodeID: slotIDByHeadNodeID,
                        ruleResult: ruleResult,
                        graph: graph,
                        sectionSlotIDs: &sectionSlotIDs,
                        sectionLines: &sectionLines
                    )
                    rowPlainTokens.append(token)
                }

                if !rowPlainTokens.isEmpty {
                    linesOut.append(rowPlainTokens.joined(separator: "  "))
                }
            }

            if linesOut.count > 1 {
                sections.append(
                    RenderedSection(
                        clusterID: cluster.id,
                        text: linesOut.joined(separator: "\n"),
                        slotIDs: sectionSlotIDs,
                        lineIndices: sectionLines.sorted()
                    )
                )
            }
        }

        let fullRendered = sections.map(\.text).joined(separator: "\n\n")
        let tierALineIndices = Set(ruleResult.tierAMatches.flatMap { $0.spans.map(\.lineIndex) })
        let safelyCoveredLineIndices = representedLineIndices.union(tierALineIndices)
        let rawFallbackLineIndices = includeRawFallbackWhenIncomplete
            ? Set(ocrLines.map(\.index)).subtracting(safelyCoveredLineIndices)
            : []
        let rawFallbackText = !rawFallbackLineIndices.isEmpty
            ? AIInputCompletenessValidator.rawLinesText(
                lineIndices: rawFallbackLineIndices.sorted(),
                ocrLines: ocrLines
            )
            : nil
        let finalRenderedText: String = {
            guard let rawFallbackText, !rawFallbackText.isEmpty else { return fullRendered }
            return "\(fullRendered)\n\n\(AIInputCompletenessValidator.rawFallbackSectionTitle)\n\(rawFallbackText)"
        }()
        return AIProjection(
            density: density,
            slotsByID: slotsByID,
            slotIDByHeadNodeID: slotIDByHeadNodeID,
            columnsByHandle: columnsByHandle,
            renderedText: finalRenderedText,
            sections: sections,
            representedLineIndices: safelyCoveredLineIndices,
            rawFallbackText: rawFallbackText,
            rawFallbackLineIndices: rawFallbackLineIndices
        )
    }

    // MARK: - 内部渲染与脱敏辅助

    private static func renderValueToken(
        headID: GraphNodeID,
        slotsByID: [Int: AIProjectedSlot],
        slotIDByHeadNodeID: [GraphNodeID: Int],
        ruleResult: RuleProjectionResult,
        graph: ScreenTextGraph,
        sectionSlotIDs: inout [Int],
        sectionLines: inout Set<Int>
    ) -> String {
        if ruleResult.tierAMaskedHeadIDs.contains(headID) {
            let categoryName = inferMaskedCategoryName(for: headID, ruleResult: ruleResult, graph: graph)
            return "⟦已遮罩·\(categoryName)⟧"
        }
        if let slotID = slotIDByHeadNodeID[headID], let slot = slotsByID[slotID] {
            sectionSlotIDs.append(slotID)
            sectionLines.formUnion(slot.lineIndices)
            let marker = slot.isPreSelectedTierB ? "[#\(slotID)*]" : "[#\(slotID)]"
            return "\(marker) \(slot.maskedDisplayText)"
        }
        return ruleResult.stitchedSpansByHeadID[headID]?.logicalText ?? graph.nodes[headID]?.text ?? ""
    }

    private static func maskTierASubspans(
        in span: StitchedTextSpan,
        graph: ScreenTextGraph,
        linesByIndex: [Int: OCRLine],
        tierAByLine: [Int: [(span: LineSpan, category: SensitiveCategory)]]
    ) -> String {
        var replacements: [(range: Range<String.Index>, replacement: String)] = []

        for seg in span.sourceMap {
            guard let node = graph.nodes[seg.nodeID],
                  let frag = node.textFragment,
                  let line = linesByIndex[frag.lineIndex],
                  let hits = tierAByLine[frag.lineIndex]
            else {
                continue
            }
            for hit in hits {
                let overlapLower = max(hit.span.range.lowerBound, frag.range.lowerBound)
                let overlapUpper = min(hit.span.range.upperBound, frag.range.upperBound)
                guard overlapLower < overlapUpper else { continue }
                let startOff = line.text.distance(from: frag.range.lowerBound, to: overlapLower)
                let endOff = line.text.distance(from: frag.range.lowerBound, to: overlapUpper)
                guard let mappedStart = span.logicalText.index(seg.logicalRange.lowerBound, offsetBy: startOff, limitedBy: seg.logicalRange.upperBound),
                      let mappedEnd = span.logicalText.index(seg.logicalRange.lowerBound, offsetBy: endOff, limitedBy: seg.logicalRange.upperBound),
                      mappedStart < mappedEnd
                else {
                    continue
                }
                replacements.append((mappedStart ..< mappedEnd, "⟦已遮罩·\(shortCategoryLabel(hit.category))⟧"))
            }
        }

        guard !replacements.isEmpty else { return span.logicalText }
        let sorted = replacements.sorted { $0.range.lowerBound > $1.range.lowerBound }
        var result = span.logicalText
        var lastLower = result.endIndex
        for item in sorted {
            guard item.range.upperBound <= lastLower else { continue }
            result.replaceSubrange(item.range, with: item.replacement)
            lastLower = item.range.lowerBound
        }
        return result
    }

    private static func inferMaskedCategoryName(
        for headID: GraphNodeID,
        ruleResult: RuleProjectionResult,
        graph: ScreenTextGraph
    ) -> String {
        if case let .sensitive(cat) = ruleResult.annotationsByNodeID[headID]?.governingLabelPolicy {
            return shortCategoryLabel(cat)
        }
        if let frag = graph.nodes[headID]?.textFragment,
           let hit = ruleResult.tierAMatches.first(where: { $0.spans.contains(where: { $0.lineIndex == frag.lineIndex }) })
        {
            return shortCategoryLabel(hit.category)
        }
        return "高敏"
    }

    private static func shortCategoryLabel(_ category: SensitiveCategory) -> String {
        switch category {
        case .credential: "凭证"
        case .idNumber: "证件号"
        case .financial: "卡号"
        case .phone: "手机号"
        case .email: "邮箱"
        case .address: "地址"
        case .personName: "人名"
        case .internalHost: "IP/主机"
        case .organization: "机构"
        case .face: "人脸"
        case .barcode: "二维码"
        case .custom: "敏感"
        }
    }

    private static func groupTablesInCluster(
        tableColumns: [GraphTableColumn],
        clusterNodeSet: Set<GraphNodeID>,
        graph: ScreenTextGraph
    ) -> [[GraphTableColumn]] {
        let inCluster = tableColumns.filter { clusterNodeSet.contains($0.headerNodeID) }
        guard !inCluster.isEmpty else { return [] }
        let byRow = Dictionary(grouping: inCluster) { graph.visualRowByNodeID[$0.headerNodeID] ?? 0 }
        return byRow.keys.sorted().compactMap { row in
            byRow[row]?.sorted { lhs, rhs in
                let x1 = graph.nodes[lhs.headerNodeID]?.bounds.rect.minX ?? 0
                let x2 = graph.nodes[rhs.headerNodeID]?.bounds.rect.minX ?? 0
                return x1 < x2
            }
        }
    }

    private static func cleanLabelDisplay(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(":") || s.hasSuffix("：") {
            s.removeLast()
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.isEmpty ? raw : s
    }

    /// 基于纯空间邻接边为无显式表单标签的文本槽位补充位置语境（例如气泡上方发言人、时间左侧会话名、引用回复前缀）。
    private static func buildNeighborContextHint(
        headNodeID: GraphNodeID,
        maskedDisplayText: String,
        graph: ScreenTextGraph,
        ruleResult: RuleProjectionResult
    ) -> String? {
        let trimmed = maskedDisplayText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func snippet(of nodeID: GraphNodeID) -> String? {
            let resolvedHead = ruleResult.annotationsByNodeID[nodeID]?.stitchedHeadID ?? nodeID
            let raw = (ruleResult.stitchedSpansByHeadID[resolvedHead]?.logicalText ?? graph.nodes[nodeID]?.text ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            if raw.count <= 24 { return raw }
            return String(raw.prefix(24)) + "…"
        }

        // 1. 同行冒号切分或紧邻右侧（如引用回复「昵称：消息」或会话列表「群名 09:28」）。
        if let rightEdge = graph.tightestEdge(from: headNodeID, direction: .inlineRight)
            ?? graph.tightestEdge(from: headNodeID, direction: .right),
           !rightEdge.features.crossesBarrier,
           let rightText = snippet(of: rightEdge.to)
        {
            if trimmed.hasSuffix(":") || trimmed.hasSuffix("：") {
                return "引用/消息前缀『\(trimmed)』，右侧紧邻『\(rightText)』"
            }
            if looksLikeChatTimestamp(rightText) {
                return "会话列表标题『\(trimmed)』，右侧时间『\(rightText)』"
            }
        }

        // 2. 正下方紧邻更大/更亮的消息正文（典型聊天发言人昵称在气泡上方）。
        if let downEdge = graph.tightestEdge(from: headNodeID, direction: .down),
           !downEdge.features.crossesBarrier,
           downEdge.weight >= 0.35,
           let downText = snippet(of: downEdge.to),
           let uNode = graph.nodes[headNodeID],
           let vNode = graph.nodes[downEdge.to],
           downEdge.features.mutedToPrimaryContrast || vNode.lineHeight >= uNode.lineHeight * 1.18
        {
            return "位于消息『\(downText)』正上方的名称/文本『\(trimmed)』"
        }

        // 3. 左侧紧邻头像/人脸视觉锚点。
        if let leftEdge = graph.tightestEdge(from: headNodeID, direction: .left),
           !leftEdge.features.crossesBarrier,
           graph.nodes[leftEdge.to]?.isVisual == true
        {
            return "紧邻头像右侧的文本『\(trimmed)』"
        }

        return nil
    }

    private static func looksLikeChatTimestamp(_ text: String) -> Bool {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 16 else { return false }
        if s.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil {
            return true
        }
        let prefixes = ["昨天", "前天", "今天", "星期", "周", "上午", "下午", "凌晨", "Yesterday", "Today"]
        return prefixes.contains(where: { s.hasPrefix($0) })
    }

    private func extractSlotIDs(from text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"\[#(\d+)\*?\]"#, options: []) else {
            return []
        }
        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        var ids: [Int] = []
        var seen: Set<Int> = []
        for match in regex.matches(in: text, options: [], range: nsRange) {
            if let r = Range(match.range(at: 1), in: text),
               let id = Int(text[r]),
               id < AIInputCompletenessValidator.rawLineIDBase,
               seen.insert(id).inserted
            {
                ids.append(id)
            }
        }
        return ids
    }
}
