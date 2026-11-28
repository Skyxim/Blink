import Foundation
import BlinkCore

// MARK: - MCSN-Node 超紧凑结构序列化器

/// 将 `ScreenSceneGraph` 编码为面向端侧小模型与可选云端决策端点的超紧凑 MCSN-Node 文本。
public enum StructuredPromptSerializer {
    /// 极简节点 ID 决策系统指令（输出从 300+ tokens 压缩至 8–25 tokens）。
    public static let compactDecisionSystemInstructions = """
    截图隐私节点决策器：仅从带 {Ni:文本}、F*/B* 视觉锚点与 @T*.C* 表格列的结构化场景中选出需打码的节点 ID。
    规则：
    1. 严格输出逗号分隔的紧凑编码：ID:类别码（如 N1:p,N2:f,F1:v,B1:v,@T1.C3:f）；严禁抄写原文或解释。
    2. 类别码：p=人名 a=地址 m=手机 e=邮箱 i=证件 f=财务金额 c=凭证密钥 h=内网主机 o=组织群名 v=人脸或二维码 u=自定义。
    3. 忽略已脱敏占位符 ⟦Rn⟧ 与普通 UI/表头词；仅当额外要求显式要求保留某默认打码项时输出 -ID（如 -F2）。
    4. 无命中时返回空字符串。
    """

    /// 将完整场景图序列化为 MCSN-Node 结构化文本。
    public static func serialize(sceneGraph: ScreenSceneGraph) -> String {
        let maskedByIndex = Dictionary(uniqueKeysWithValues: sceneGraph.maskedLines.map { ($0.index, $0.text) })
        let omitSingleMainHeader = sceneGraph.regions.count == 1
            && sceneGraph.regions[0].role == .main
            && !regionHasChatBlocks(sceneGraph.regions[0])

        var lines: [String] = []
        for region in sceneGraph.regions {
            if !omitSingleMainHeader {
                lines.append(formatRegionHeader(region))
            }
            for block in region.blocks {
                lines.append(contentsOf: formatBlock(block, sceneGraph: sceneGraph, maskedByIndex: maskedByIndex))
            }
            for visualID in region.standaloneVisualIDs {
                if let formatted = formatStandaloneVisual(visualID, sceneGraph: sceneGraph) {
                    lines.append(formatted)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 组装最终送入决策模型的任务正文（预设 + 可选临时指令 + MCSN 场景片段）。
    public static func formatDecisionPrompt(
        prompt: ResolvedPrompt,
        sceneText: String,
        allowsExplicitKeepOverride: Bool = false
    ) -> String {
        var sections: [String] = []
        sections.append("预设：\(prompt.presetBody)")
        if let directive = prompt.customDirective, !directive.isEmpty {
            sections.append("额外要求：\(directive)")
        }
        if allowsExplicitKeepOverride {
            sections.append("提示：若需取消快速通道默认打码项，请以 -ID 标注（例如 -F2）。")
        }
        sections.append("场景：\n\(sceneText)")
        return sections.joined(separator: "\n")
    }

    // MARK: - 块级序列化辅助（供 SceneGraphChunker 共用）

    static func formatRegionHeader(_ region: ScreenRegion) -> String {
        if regionHasChatBlocks(region) {
            return "\(region.id) [\(region.role.rawValue)|chat]"
        }
        return "\(region.id) [\(region.role.rawValue)]"
    }

    static func formatBlock(
        _ block: LayoutBlock,
        sceneGraph: ScreenSceneGraph,
        maskedByIndex: [Int: String]
    ) -> [String] {
        switch block {
        case let .paragraph(lineIndices, tier):
            return lineIndices.compactMap { lineIdx in
                guard let masked = maskedByIndex[lineIdx], !masked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                let marked = CandidateSpanTokenizer.renderInlineMarkedText(
                    maskedText: masked,
                    nodeIDs: sceneGraph.candidateSpansByLine[lineIdx] ?? [],
                    candidatesByID: sceneGraph.candidatesByID
                )
                switch tier {
                case .title:
                    return "\(marked)(H1)"
                case .meta:
                    return "\(marked)(meta)"
                case .body:
                    return marked
                }
            }

        case let .chatBubble(bubble):
            let prefix: String
            switch bubble.role {
            case .incomingLeft:
                prefix = bubble.avatarID.map { "[L \($0.rawValue)]" } ?? "[L]"
            case .outgoingRight:
                prefix = bubble.avatarID.map { "[R \($0.rawValue)]" } ?? "[R]"
            case .systemCenter:
                prefix = "[C]"
            }

            var parts: [String] = []
            if let senderID = bubble.senderNodeID, let senderNode = sceneGraph.candidatesByID[senderID] {
                parts.append("{\(senderID.rawValue):\(senderNode.surfaceText)}(sender)")
            }
            let bodyParts = bubble.bodyLineIndices.compactMap { lineIdx -> String? in
                guard let masked = maskedByIndex[lineIdx], !masked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                let marked = CandidateSpanTokenizer.renderInlineMarkedText(
                    maskedText: masked,
                    nodeIDs: sceneGraph.candidateSpansByLine[lineIdx] ?? [],
                    candidatesByID: sceneGraph.candidatesByID
                )
                return bubble.role == .systemCenter ? "\(marked)(meta)" : marked
            }
            if !bodyParts.isEmpty {
                parts.append(bodyParts.joined(separator: " "))
            }
            guard !parts.isEmpty else { return [] }
            return ["\(prefix) \(parts.joined(separator: " | "))"]

        case let .keyValueRows(rows):
            return rows.compactMap { row in
                guard let masked = maskedByIndex[row.valueLineIndex] else { return nil }
                let valueDisplay = extractValueSegment(maskedLine: masked, keyText: row.keyText)
                let markedValue = CandidateSpanTokenizer.renderInlineMarkedText(
                    maskedText: valueDisplay,
                    nodeIDs: row.valueNodeIDs,
                    candidatesByID: sceneGraph.candidatesByID
                )
                return "[KV] \(row.keyText): \(markedValue)"
            }

        case let .table(table):
            let headerLine = formatTableHeader(table)
            let dataRows = formatTableDataRows(table, sceneGraph: sceneGraph)
            return [headerLine] + dataRows.map(\.text)

        case let .terminal(lineIndices):
            return lineIndices.compactMap { lineIdx in
                guard let masked = maskedByIndex[lineIdx], !masked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                let marked = CandidateSpanTokenizer.renderInlineMarkedText(
                    maskedText: masked,
                    nodeIDs: sceneGraph.candidateSpansByLine[lineIdx] ?? [],
                    candidatesByID: sceneGraph.candidatesByID
                )
                return "[TERM] \(marked)"
            }
        }
    }

    static func formatTableHeader(_ table: TableBlock) -> String {
        let cols = table.columns.map { "C\($0.columnIndex):\($0.headerTitle)" }.joined(separator: " | ")
        return "\(table.tableID) [\(cols)]"
    }

    static func formatTableDataRows(
        _ table: TableBlock,
        sceneGraph: ScreenSceneGraph
    ) -> [(text: String, nodeIDs: [CandidateNodeID], lineIndices: [Int])] {
        // 按 1-based rowIndex × columnIndex 映射单元格节点。
        var cellsByRowAndCol: [Int: [Int: [RedactionCandidateNode]]] = [:]
        for col in table.columns {
            for nodeID in col.cellNodeIDs {
                guard let node = sceneGraph.candidatesByID[nodeID] else { continue }
                if case let .tableCell(_, colIdx, _, rowIdx) = node.structuralContext {
                    cellsByRowAndCol[rowIdx, default: [:]][colIdx, default: []].append(node)
                }
            }
        }

        var formattedRows: [(text: String, nodeIDs: [CandidateNodeID], lineIndices: [Int])] = []
        guard table.rowCount > 0 else { return [] }

        for rIdx in 1 ... table.rowCount {
            var cellTexts: [String] = []
            var rowNodeIDs: [CandidateNodeID] = []
            var rowLineIndices: [Int] = []
            for col in table.columns {
                let nodes = cellsByRowAndCol[rIdx]?[col.columnIndex] ?? []
                if nodes.isEmpty {
                    cellTexts.append("-")
                } else {
                    let rendered = nodes.map { "{\($0.id.rawValue):\($0.surfaceText)}" }.joined(separator: " ")
                    cellTexts.append(rendered)
                    rowNodeIDs.append(contentsOf: nodes.map(\.id))
                    rowLineIndices.append(contentsOf: nodes.compactMap(\.lineIndex))
                }
            }
            formattedRows.append((
                text: "r\(rIdx): \(cellTexts.joined(separator: " | "))",
                nodeIDs: rowNodeIDs,
                lineIndices: rowLineIndices
            ))
        }
        return formattedRows
    }

    static func formatStandaloneVisual(
        _ visualID: CandidateNodeID,
        sceneGraph: ScreenSceneGraph
    ) -> String? {
        guard let node = sceneGraph.candidatesByID[visualID] else { return nil }
        if case let .visual(roleDesc, nearbyText) = node.structuralContext {
            if let nearbyText, !nearbyText.isEmpty {
                return "[\(visualID.rawValue):\(roleDesc) near \"\(nearbyText)\"]"
            }
            return "[\(visualID.rawValue):\(roleDesc)]"
        }
        return "[\(visualID.rawValue):\(node.surfaceText)]"
    }

    private static func regionHasChatBlocks(_ region: ScreenRegion) -> Bool {
        region.blocks.contains {
            if case .chatBubble = $0 { return true }
            return false
        }
    }

    private static func extractValueSegment(maskedLine: String, keyText: String) -> String {
        let trimmed = maskedLine.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(keyText) {
            let afterKey = trimmed.dropFirst(keyText.count).trimmingCharacters(in: .whitespaces)
            if afterKey.hasPrefix(":") || afterKey.hasPrefix("：") || afterKey.hasPrefix("=") {
                return String(afterKey.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
        }
        return trimmed
    }
}

// MARK: - 按结构边界切分的分片器（支持跨片 Sticky Table Header）

/// 按结构边界切分后的单个场景图分片，全局节点编号 `N0..Nk` 跨片唯一不重置。
public struct SceneGraphChunk: Sendable, Hashable {
    public let text: String
    public let candidateNodeIDs: [CandidateNodeID]
    public let lineIndices: [Int]

    public init(text: String, candidateNodeIDs: [CandidateNodeID], lineIndices: [Int]) {
        self.text = text
        self.candidateNodeIDs = candidateNodeIDs
        self.lineIndices = lineIndices
    }
}

/// 严格按 `ScreenRegion` → `LayoutBlock` 原子边界切分 `ScreenSceneGraph`；
/// 超大表格跨片切分时在续片头部自动重放一行 `@T1 [C1:... | C2:...]` Sticky Table Header。
public enum SceneGraphChunker {
    private struct AtomicUnit {
        let text: String
        let nodeIDs: [CandidateNodeID]
        let lineIndices: [Int]
        /// 若属于跨片可拆表格的数据行，记录对应的 Sticky 表头行。
        let stickyHeader: String?
        let regionHeader: String?
    }

    public static func makeChunks(
        sceneGraph: ScreenSceneGraph,
        maxTokensPerChunk: Int,
        tokenCounter: (String) -> Int = SemanticChunker.estimateTokenCount
    ) -> [SceneGraphChunk] {
        let safeBudget = max(80, maxTokensPerChunk)
        let maskedByIndex = Dictionary(uniqueKeysWithValues: sceneGraph.maskedLines.map { ($0.index, $0.text) })
        let omitSingleMainHeader = sceneGraph.regions.count == 1
            && sceneGraph.regions[0].role == .main
            && !sceneGraph.regions[0].blocks.contains {
                if case .chatBubble = $0 { return true }
                return false
            }

        var units: [AtomicUnit] = []
        for region in sceneGraph.regions {
            let rHeader = omitSingleMainHeader ? nil : StructuredPromptSerializer.formatRegionHeader(region)

            for block in region.blocks {
                switch block {
                case let .table(table):
                    let headerText = StructuredPromptSerializer.formatTableHeader(table)
                    let dataRows = StructuredPromptSerializer.formatTableDataRows(table, sceneGraph: sceneGraph)
                    for row in dataRows {
                        units.append(AtomicUnit(
                            text: row.text,
                            nodeIDs: row.nodeIDs,
                            lineIndices: row.lineIndices,
                            stickyHeader: headerText,
                            regionHeader: rHeader
                        ))
                    }

                case let .keyValueRows(kvRows):
                    for row in kvRows {
                        let rendered = StructuredPromptSerializer.formatBlock(.keyValueRows([row]), sceneGraph: sceneGraph, maskedByIndex: maskedByIndex)
                        if let line = rendered.first {
                            units.append(AtomicUnit(
                                text: line,
                                nodeIDs: row.valueNodeIDs,
                                lineIndices: [row.valueLineIndex],
                                stickyHeader: nil,
                                regionHeader: rHeader
                            ))
                        }
                    }

                case let .chatBubble(bubble):
                    let rendered = StructuredPromptSerializer.formatBlock(block, sceneGraph: sceneGraph, maskedByIndex: maskedByIndex)
                    guard !rendered.isEmpty else { continue }
                    var ids: [CandidateNodeID] = []
                    if let avatarID = bubble.avatarID { ids.append(avatarID) }
                    if let senderID = bubble.senderNodeID { ids.append(senderID) }
                    for idx in bubble.bodyLineIndices {
                        ids.append(contentsOf: sceneGraph.candidateSpansByLine[idx] ?? [])
                    }
                    units.append(AtomicUnit(
                        text: rendered.joined(separator: "\n"),
                        nodeIDs: ids,
                        lineIndices: bubble.bodyLineIndices,
                        stickyHeader: nil,
                        regionHeader: rHeader
                    ))

                case let .paragraph(lineIndices, _), let .terminal(lineIndices):
                    let rendered = StructuredPromptSerializer.formatBlock(block, sceneGraph: sceneGraph, maskedByIndex: maskedByIndex)
                    for (offset, textLine) in rendered.enumerated() {
                        let lineIdx = offset < lineIndices.count ? lineIndices[offset] : (lineIndices.first ?? 0)
                        units.append(AtomicUnit(
                            text: textLine,
                            nodeIDs: sceneGraph.candidateSpansByLine[lineIdx] ?? [],
                            lineIndices: [lineIdx],
                            stickyHeader: nil,
                            regionHeader: rHeader
                        ))
                    }
                }
            }

            for visualID in region.standaloneVisualIDs {
                if let formatted = StructuredPromptSerializer.formatStandaloneVisual(visualID, sceneGraph: sceneGraph) {
                    units.append(AtomicUnit(
                        text: formatted,
                        nodeIDs: [visualID],
                        lineIndices: [],
                        stickyHeader: nil,
                        regionHeader: rHeader
                    ))
                }
            }
        }

        guard !units.isEmpty else { return [] }

        var chunks: [SceneGraphChunk] = []
        var currentLines: [String] = []
        var currentNodeIDs: [CandidateNodeID] = []
        var currentLineIndices: [Int] = []
        var currentTokens = 0
        var activeRegionHeader: String?
        var activeStickyTableHeader: String?

        func flushCurrentChunk() {
            guard !currentLines.isEmpty else { return }
            chunks.append(SceneGraphChunk(
                text: currentLines.joined(separator: "\n"),
                candidateNodeIDs: deduplicateOrdered(currentNodeIDs),
                lineIndices: deduplicateOrdered(currentLineIndices)
            ))
            currentLines.removeAll(keepingCapacity: true)
            currentNodeIDs.removeAll(keepingCapacity: true)
            currentLineIndices.removeAll(keepingCapacity: true)
            currentTokens = 0
            activeRegionHeader = nil
            activeStickyTableHeader = nil
        }

        for unit in units {
            var preludeLines: [String] = []
            if let rHeader = unit.regionHeader, rHeader != activeRegionHeader {
                preludeLines.append(rHeader)
            }
            if let sticky = unit.stickyHeader, sticky != activeStickyTableHeader {
                preludeLines.append(sticky)
            }

            let additionText = (preludeLines + [unit.text]).joined(separator: "\n")
            let additionTokens = tokenCounter(additionText + "\n")

            if !currentLines.isEmpty, currentTokens + additionTokens > safeBudget {
                flushCurrentChunk()
                // 新分片头部自动重放区域头与 Sticky Table Header。
                var freshPrelude: [String] = []
                if let rHeader = unit.regionHeader {
                    freshPrelude.append(rHeader)
                    activeRegionHeader = rHeader
                }
                if let sticky = unit.stickyHeader {
                    freshPrelude.append(sticky)
                    activeStickyTableHeader = sticky
                }
                currentLines.append(contentsOf: freshPrelude)
                currentLines.append(unit.text)
                currentNodeIDs.append(contentsOf: unit.nodeIDs)
                currentLineIndices.append(contentsOf: unit.lineIndices)
                currentTokens = tokenCounter(currentLines.joined(separator: "\n") + "\n")
            } else {
                if let rHeader = unit.regionHeader, rHeader != activeRegionHeader {
                    currentLines.append(rHeader)
                    activeRegionHeader = rHeader
                }
                if let sticky = unit.stickyHeader, sticky != activeStickyTableHeader {
                    currentLines.append(sticky)
                    activeStickyTableHeader = sticky
                }
                currentLines.append(unit.text)
                currentNodeIDs.append(contentsOf: unit.nodeIDs)
                currentLineIndices.append(contentsOf: unit.lineIndices)
                currentTokens += additionTokens
            }
        }

        flushCurrentChunk()
        return chunks
    }

    private static func deduplicateOrdered<T: Hashable>(_ items: [T]) -> [T] {
        var seen: Set<T> = []
        return items.filter { seen.insert($0).inserted }
    }
}

// MARK: - 紧凑决策码解析器（CompactDecisionParser）

/// 解析本地/远程模型返回的紧凑节点决策编码（如 `N1:p,F1:v,-F2,@T1.C3:f`）。
/// 支持自动剥离 `<think>...</think>` 与 Markdown 代码块，容错逗号/空格/换行分隔以及 JSON 数组/对象形态。
public enum CompactDecisionParser {
    /// 解析原始模型文本为 `[NodeDecision]`。
    public static func parse(_ rawText: String) -> [NodeDecision] {
        let withoutThinking = SemanticResponseParser.stripThinkingBlocks(from: rawText)
        let strippedFence = stripMarkdownFences(from: withoutThinking)
        let cleaned = strippedFence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        let lower = cleaned.lowercased()
        if lower == "none" || lower == "null" || lower == "无" || lower == "[]" || lower == "{}" {
            return []
        }

        // 1. 优先尝试 JSON 形态（`{"hits": [...]}`、`{"decisions": [...]}`、`["N1:p", "-F2"]`）。
        if let jsonDecisions = tryParseJSONForm(cleaned) {
            return deduplicate(jsonDecisions)
        }

        // 2. 常规紧凑编码形态（逗号、中文逗号、空白或换行分隔）。
        let tokens = cleaned
            .components(separatedBy: CharacterSet(charactersIn: ",，;\n\r\t "))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'`[]{}")) }
            .filter { !$0.isEmpty }

        let parsed = tokens.compactMap { parseSingleToken($0) }
        return deduplicate(parsed)
    }

    /// 解析单个紧凑编码条目（供 `FoundationModelsEngine` `@Generable` 的 `hits: [String]` 数组直接复用）。
    public static func parseTokens(_ tokens: [String]) -> [NodeDecision] {
        let expanded = tokens.flatMap { token in
            token.components(separatedBy: CharacterSet(charactersIn: ",，;\n\r\t "))
        }
        let parsed = expanded.compactMap { parseSingleToken($0) }
        return deduplicate(parsed)
    }

    /// 解析单条编码，如 `N1:p`、`F1:v`、`-F2`、`@T1.C3:f`、`N5:personName`。
    public static func parseSingleToken(_ rawToken: String) -> NodeDecision? {
        var token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\"'`()[]{}"))
        guard !token.isEmpty else { return nil }

        // 显式保留豁免前缀 `-`（如 `-F2`、`-N3`、`-@T1.C4`）。
        if token.hasPrefix("-") {
            token.removeFirst()
            let idPart = token.split(separator: ":", maxSplits: 1).first.map(String.init) ?? token
            guard let normalizedID = normalizeNodeID(idPart) else { return nil }
            let defaultCategory = defaultCategoryForVisualOrText(nodeID: normalizedID)
            return NodeDecision(
                nodeID: normalizedID,
                action: .keep,
                category: defaultCategory,
                confidence: 1.0,
                shortLabel: nil
            )
        }

        let parts = token.split(separator: ":", maxSplits: 1)
        let idPart = String(parts[0])
        guard let normalizedID = normalizeNodeID(idPart) else { return nil }

        let categoryCode = parts.count > 1 ? String(parts[1]) : nil
        let category = mapCategoryCode(categoryCode, for: normalizedID)
        return NodeDecision(
            nodeID: normalizedID,
            action: .redact,
            category: category,
            confidence: 1.0,
            shortLabel: nil
        )
    }

    // MARK: - 类别码与节点 ID 规范化

    public static func mapCategoryCode(_ rawCode: String?, for nodeID: CandidateNodeID) -> SensitiveCategory {
        guard let rawCode else {
            return defaultCategoryForVisualOrText(nodeID: nodeID)
        }
        let code = rawCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")

        switch code {
        case "p", "person", "personname", "name":
            return .personName
        case "a", "addr", "address", "location":
            return .address
        case "m", "phone", "mobile", "tel", "phonenumber":
            return .phone
        case "e", "email", "mail", "emailaddress":
            return .email
        case "i", "id", "idnumber", "idcard", "identity":
            return .idNumber
        case "f", "fin", "financial", "finance", "money", "amount", "salary", "bankcard":
            return .financial
        case "c", "cred", "credential", "secret", "key", "token", "password":
            return .credential
        case "h", "host", "internalhost", "ip", "domain":
            return .internalHost
        case "o", "org", "organization", "company", "group":
            return .organization
        case "v", "visual", "avatar", "face", "barcode", "qr", "qrcode":
            if nodeID.rawValue.hasPrefix("B") {
                return .barcode
            }
            if nodeID.rawValue.hasPrefix("F") || nodeID.rawValue.hasPrefix("G") {
                return .face
            }
            return code == "barcode" || code == "qr" || code == "qrcode" ? .barcode : .face
        case "u", "custom":
            return .custom
        default:
            return defaultCategoryForVisualOrText(nodeID: nodeID)
        }
    }

    private static func defaultCategoryForVisualOrText(nodeID: CandidateNodeID) -> SensitiveCategory {
        if nodeID.rawValue.hasPrefix("F") || nodeID.rawValue.hasPrefix("G") {
            return .face
        }
        if nodeID.rawValue.hasPrefix("B") {
            return .barcode
        }
        return .custom
    }

    /// 校验并规范化节点 ID（支持 `N0..Nk`、`F1..Fm`、`B1..Bj`、`G1..Gm`、`@T1.C3`）。
    private static func normalizeNodeID(_ raw: String) -> CandidateNodeID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }

        // `@T<digits>.C<digits>`
        if trimmed.hasPrefix("@T") {
            let body = trimmed.dropFirst(2)
            let parts = body.split(separator: ".", maxSplits: 1)
            guard parts.count == 2,
                  !parts[0].isEmpty, parts[0].allSatisfy(\.isNumber),
                  parts[1].hasPrefix("C"),
                  parts[1].count >= 2,
                  parts[1].dropFirst().allSatisfy(\.isNumber)
            else {
                return nil
            }
            return CandidateNodeID(trimmed)
        }

        // `N<digits>`, `F<digits>`, `B<digits>`, `G<digits>`
        guard let prefix = trimmed.first,
              prefix == "N" || prefix == "F" || prefix == "B" || prefix == "G",
              trimmed.count >= 2,
              trimmed.dropFirst().allSatisfy(\.isNumber)
        else {
            return nil
        }
        return CandidateNodeID(trimmed)
    }

    // MARK: - 容错 JSON 与 Markdown 剥离

    private static func stripMarkdownFences(from text: String) -> String {
        guard text.contains("```") else { return text }
        guard let regex = try? NSRegularExpression(pattern: #"```[A-Za-z0-9_-]*\s*\n?([\s\S]*?)```"#, options: []) else {
            return text.replacingOccurrences(of: "```", with: "")
        }
        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else {
            return text.replacingOccurrences(of: "```", with: "")
        }
        let extracted = matches.compactMap { match -> String? in
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
        return extracted.joined(separator: "\n")
    }

    private struct HitsEnvelope: Decodable {
        let hits: [String]?
        let decisions: [StructuredDecisionItem]?
    }

    private struct StructuredDecisionItem: Decodable {
        let id: String
        let action: String?
        let category: String?
        let confidence: Float?
    }

    private static func tryParseJSONForm(_ text: String) -> [NodeDecision]? {
        guard text.first == "{" || text.first == "[",
              let data = text.data(using: .utf8)
        else {
            return nil
        }

        let decoder = JSONDecoder()
        if let stringArray = try? decoder.decode([String].self, from: data) {
            return parseTokens(stringArray)
        }
        if let itemArray = try? decoder.decode([StructuredDecisionItem].self, from: data) {
            return itemArray.compactMap(convertStructuredItem)
        }
        if let envelope = try? decoder.decode(HitsEnvelope.self, from: data) {
            if let hits = envelope.hits {
                return parseTokens(hits)
            }
            if let decisions = envelope.decisions {
                return decisions.compactMap(convertStructuredItem)
            }
        }
        return nil
    }

    private static func convertStructuredItem(_ item: StructuredDecisionItem) -> NodeDecision? {
        guard let nodeID = normalizeNodeID(item.id) else { return nil }
        let actionStr = item.action?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let action: DecisionAction = (actionStr == "keep" || actionStr == "preserve") ? .keep : .redact
        let category = mapCategoryCode(item.category, for: nodeID)
        return NodeDecision(
            nodeID: nodeID,
            action: action,
            category: category,
            confidence: item.confidence ?? 1.0,
            shortLabel: nil
        )
    }

    private static func deduplicate(_ decisions: [NodeDecision]) -> [NodeDecision] {
        var order: [CandidateNodeID] = []
        var map: [CandidateNodeID: NodeDecision] = [:]
        for decision in decisions {
            if let existing = map[decision.nodeID] {
                if decision.confidence > existing.confidence {
                    map[decision.nodeID] = decision
                }
            } else {
                order.append(decision.nodeID)
                map[decision.nodeID] = decision
            }
        }
        return order.compactMap { map[$0] }
    }
}
