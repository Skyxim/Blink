import CoreGraphics
import Foundation
import BlinkCore
import NaturalLanguage

// MARK: - 三档敏感度与内容标注模型（独立于底层纯空间图）

/// 证据裁决分档：
/// - `tierA`：确定高敏，快速通道毫秒级直出并脱敏为 `⟦已遮罩·类别⟧`；
/// - `tierB`：语境依赖，按图反向标签与上下文算分，高分预选 `[#n*]`、中分仅建议，AI 可新增也可通过 `keep` 降级误报；
/// - `tierC`：公共与结构豁免（标签/宏观地名/公共品牌/开发符号/空值），默认放行。
public enum SensitivityTier: String, Sendable, Hashable {
    case tierA
    case tierB
    case tierC
}

/// 挂载在 `ScreenTextGraph` 节点之外的内容分析标注（不污染底层纯空间图）。
public struct NodeContentAnnotation: Sendable, Hashable {
    public let nodeID: GraphNodeID
    /// 内容分析层算出的标签倾向分 `[0, 1]`。
    public let labelScore: Float
    /// 是否确认作为受保护标签/表头（永不分配打码 ID）。
    public let isProtectedLabel: Bool
    /// 该节点作为标签时的策略（敏感 / 非敏感 / 排除 / 未知）。
    public let labelPolicy: LabelPolicy
    /// 是否作为二维表格列头节点。
    public let isTableHeader: Bool
    /// 若该节点由某个标签/表头治理，记录主治理节点 ID、文本与策略。
    public let governingLabelID: GraphNodeID?
    public let governingLabelText: String?
    public let governingLabelPolicy: LabelPolicy
    /// 是否属于空值或状态占位词。
    public let isEmptyPlaceholder: Bool
    /// 是否属于知名公共品牌/机构。
    public let isPublicBrand: Bool
    /// 地理分级结果（非地名时为 `nil`）。
    public let geoGranularity: GeoGranularity?
    /// 所属跨行缝合链的首节点 ID（非缝合链成员时为自身 ID）。
    public let stitchedHeadID: GraphNodeID

    public init(
        nodeID: GraphNodeID,
        labelScore: Float = 0,
        isProtectedLabel: Bool = false,
        labelPolicy: LabelPolicy = .unknown,
        isTableHeader: Bool = false,
        governingLabelID: GraphNodeID? = nil,
        governingLabelText: String? = nil,
        governingLabelPolicy: LabelPolicy = .unknown,
        isEmptyPlaceholder: Bool = false,
        isPublicBrand: Bool = false,
        geoGranularity: GeoGranularity? = nil,
        stitchedHeadID: GraphNodeID
    ) {
        self.nodeID = nodeID
        self.labelScore = labelScore
        self.isProtectedLabel = isProtectedLabel
        self.labelPolicy = labelPolicy
        self.isTableHeader = isTableHeader
        self.governingLabelID = governingLabelID
        self.governingLabelText = governingLabelText
        self.governingLabelPolicy = governingLabelPolicy
        self.isEmptyPlaceholder = isEmptyPlaceholder
        self.isPublicBrand = isPublicBrand
        self.geoGranularity = geoGranularity
        self.stitchedHeadID = stitchedHeadID
    }
}

/// 图遍历发现的规范二维表格列（仅在严格满足非标签数据列条件时生成）。
public struct GraphTableColumn: Sendable, Hashable {
    public let handle: String
    public let headerNodeID: GraphNodeID
    public let headerText: String
    public let headerPolicy: LabelPolicy
    /// 该列下所有数据单元格的缝合首节点 ID（严格不含表头）。
    public let cellHeadNodeIDs: [GraphNodeID]

    public init(
        handle: String,
        headerNodeID: GraphNodeID,
        headerText: String,
        headerPolicy: LabelPolicy,
        cellHeadNodeIDs: [GraphNodeID]
    ) {
        self.handle = handle
        self.headerNodeID = headerNodeID
        self.headerText = headerText
        self.headerPolicy = headerPolicy
        self.cellHeadNodeIDs = cellHeadNodeIDs
    }
}

/// 内容分析与规则投影汇总结果（供快速通道直接产出建议，同时为 `AIProjection` 提供受保护标签与预选状态）。
public struct RuleProjectionResult: Sendable {
    public let annotationsByNodeID: [GraphNodeID: NodeContentAnnotation]
    public let protectedLabelIndex: ProtectedLabelIndex
    /// 最紧边优先递归产出的高置信 `标签 → 值首节点` 主从绑定。
    public let primaryBindings: [GraphWalkEngine.PrimaryBinding]
    /// 每个缝合首节点对应的完整跨行逻辑文本（带 `sourceMap`）。
    public let stitchedSpansByHeadID: [GraphNodeID: StitchedTextSpan]
    /// 严格校验通过的表格列（按列句柄 `c1`, `c2`... 索引）。
    public let tableColumns: [GraphTableColumn]
    /// 经三档仲裁与 `LabelGuard` 清理后的快速通道最终文本命中。
    public let fastRuleMatches: [RuleMatch]
    /// Tier A 确定高敏命中（用于 AI 脱敏为 `⟦已遮罩·类别⟧` 与本机 SoM 涂黑）。
    public let tierAMatches: [RuleMatch]
    /// Tier A 已完全遮罩的缝合首节点集合（AI 侧不分配编号）。
    public let tierAMaskedHeadIDs: Set<GraphNodeID>
    /// Tier B 已预选启用的缝合首节点集合（AI 侧标 `[#n*]`，允许 AI `keep` 纠偏）。
    public let tierBPreSelectedHeadIDs: Set<GraphNodeID>
    /// Tier B 预选节点对应的规则匹配稳定 ID 映射（用于 AI `keep` 时精准降级快速通道误报）。
    public let tierBSuggestionIDsByHeadID: [GraphNodeID: Set<SuggestionID>]
    /// 无效自定义正则诊断。
    public let invalidCustomRegexes: [InvalidCustomRegex]
}

// MARK: - 上层 A：规则投影与三档证据仲裁引擎

/// 在纯 `ScreenTextGraph` 之上执行内容分析与规则投影：
/// 1. 计算节点标签倾向分并锁定受保护标签；
/// 2. 借助 `GraphWalkEngine` 最紧边优先递归完成标签→值绑定、跨行缝合与严格表格列延伸；
/// 3. 在完整 `StitchedTextSpan.logicalText` 上运行正则、细粒度住址、NER 与字段/列直驱；
/// 4. 借 `walkReverse` 反向查治理标签执行 Tier A/B/C 三档仲裁（根治地区、品牌、SHA、Luhn 订单号、空值误打）；
/// 5. 全通道统一过 `LabelGuard` 守住「标题命中率 = 0」。
public enum RuleProjection {
    public static func analyze(
        graph: ScreenTextGraph,
        ocrLines: [OCRLine],
        config: RedactionConfig,
        ruleEngine: RuleRedactionEngine = RuleRedactionEngine()
    ) -> RuleProjectionResult {
        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })

        // 第 1 步：计算所有文本节点的标签倾向分（内容分析层独立计算，不写入 ScreenTextGraph）。
        var labelScores: [GraphNodeID: Float] = [:]
        var labelPolicies: [GraphNodeID: LabelPolicy] = [:]

        for node in graph.nodes.values {
            guard let fragment = node.textFragment else { continue }
            let policy = FieldLabelLexicon.evaluatePolicy(for: fragment.text)
            labelPolicies[node.id] = policy
            labelScores[node.id] = computeLabelScore(
                node: node,
                fragment: fragment,
                policy: policy,
                graph: graph
            )
        }

        // 初步候选标签集合（高分标签在递归配对时既作为主端起点，也作为目标屏障）。
        let candidateLabelIDs = Set(labelScores.compactMap { id, score in
            score >= 0.55 ? id : nil
        })

        // 第 2 步：利用纯图「最紧边优先递归」完成主从配对（统一解决单行双 KV / 4 框双列 / 上下堆叠表单 / 纵向 KV）。
        // 先检测是否存在严格二维表格列头（同一视觉行 ≥ 2 个标签、无横向配对、且下方有 ≥ 2 行对齐非标签数据）。
        let (tableColumns, tableHeaderIDs, tableCellNodeIDs) = detectStrictTableColumns(
            graph: graph,
            candidateLabelIDs: candidateLabelIDs,
            labelScores: labelScores,
            labelPolicies: labelPolicies
        )

        // 排除已确认为表格表头的节点后，对其余标签执行全局最紧边优先配对。
        let formLabelCandidates = candidateLabelIDs.subtracting(tableHeaderIDs)
        let primaryBindings = GraphWalkEngine.resolveTightestBindings(
            in: graph,
            sourceIDs: formLabelCandidates,
            isBlockedTarget: { targetID in
                candidateLabelIDs.contains(targetID)
                    || tableHeaderIDs.contains(targetID)
                    || (graph.nodes[targetID]?.isVisual == true)
            },
            minWeight: 0.48
        )

        // 确定最终受保护标签集合：
        // - 显式冒号结尾的高分标签；
        // - 成功绑定了非标签值的表单标签；
        // - 严格二维表格表头；
        // - 命中字段词表且字色偏浅的独立标签。
        var protectedNodeIDs: Set<GraphNodeID> = tableHeaderIDs
        var governingByTargetID: [GraphNodeID: (labelID: GraphNodeID, weight: Float)] = [:]

        for binding in primaryBindings {
            protectedNodeIDs.insert(binding.sourceID)
            governingByTargetID[binding.targetID] = (binding.sourceID, binding.weight)
        }
        for col in tableColumns {
            for cellID in col.cellHeadNodeIDs {
                if governingByTargetID[cellID] == nil {
                    governingByTargetID[cellID] = (col.headerNodeID, 0.85)
                }
            }
        }
        for (nodeID, score) in labelScores where score >= 0.72 {
            // 高置信冒号标签或浅灰词表标签，即使右侧为空也受保护。
            if let node = graph.nodes[nodeID],
               let frag = node.textFragment,
               frag.endsWithDelimiter || FieldLabelLexicon.isKnownFieldLabel(frag.text)
            {
                protectedNodeIDs.insert(nodeID)
            }
        }

        // 第 3 步：对非标签文本节点沿最紧 `down` 续行边缝合为 `StitchedTextSpan`（治愈跨行地址、多行气泡、折行单元格）。
        var stitchedSpansByHeadID: [GraphNodeID: StitchedTextSpan] = [:]
        var headIDByNodeID: [GraphNodeID: GraphNodeID] = [:]
        var consumedInChain: Set<GraphNodeID> = []

        let nonLabelTextNodeIDs = graph.orderedNodeIDs.filter { id in
            guard let node = graph.nodes[id], !node.isVisual else { return false }
            return !protectedNodeIDs.contains(id)
        }

        for nodeID in nonLabelTextNodeIDs {
            guard !consumedInChain.contains(nodeID) else { continue }
            // 表格单格允许折行，但不应跨行合并不同表格行（若下一行在同列已作为独立数据格且有同视觉行其他列单元格，则停止）。
            let isTableCell = tableCellNodeIDs.contains(nodeID)
            if let span = GraphWalkEngine.stitchContinuation(
                from: nodeID,
                in: graph,
                minWeight: 0.66,
                maxNodes: isTableCell ? 3 : 8,
                shouldStopBefore: { nextID, edge in
                    if protectedNodeIDs.contains(nextID) || candidateLabelIDs.contains(nextID) {
                        return true
                    }
                    if governingByTargetID[nextID] != nil {
                        return true
                    }
                    if isTableCell {
                        // 如果 nextID 所在视觉行存在其他同表列的单元格，说明 nextID 是表格的下一行新记录，而非当前格折行！
                        if let nextRow = graph.visualRowByNodeID[nextID] {
                            let rowHasOtherCells = tableCellNodeIDs.contains { otherID in
                                otherID != nextID && graph.visualRowByNodeID[otherID] == nextRow
                            }
                            if rowHasOtherCells {
                                return true
                            }
                        }
                        return edge.features.gapRatio > 0.55
                    }
                    return false
                }
            ) {
                stitchedSpansByHeadID[nodeID] = span
                for memberID in span.nodeIDs {
                    consumedInChain.insert(memberID)
                    headIDByNodeID[memberID] = nodeID
                    // 链内所有成员共享首节点的治理标签。
                    if memberID != nodeID, let gov = governingByTargetID[nodeID] {
                        governingByTargetID[memberID] = gov
                    }
                }
            }
        }

        // 构建受保护字符区间索引（供 LabelGuard 统一扣除）。
        var protectedRangesByLine: [Int: [Range<String.Index>]] = [:]
        for nodeID in protectedNodeIDs {
            guard let node = graph.nodes[nodeID], let frag = node.textFragment else { continue }
            let upper = frag.delimiterEndIndex ?? frag.range.upperBound
            protectedRangesByLine[frag.lineIndex, default: []].append(frag.range.lowerBound ..< upper)
        }
        let protectedIndex = ProtectedLabelIndex(
            protectedRangesByLine: protectedRangesByLine,
            protectedNodeIDs: protectedNodeIDs
        )

        // 构建外挂标注表 NodeAnnotations。
        var annotationsByNodeID: [GraphNodeID: NodeContentAnnotation] = [:]
        for node in graph.nodes.values {
            let govInfo = resolveGoverningLabel(
                for: node.id,
                directGoverning: governingByTargetID,
                protectedNodeIDs: protectedNodeIDs,
                graph: graph,
                labelPolicies: labelPolicies
            )
            let text = node.text ?? ""
            let isEmpty = !node.isVisual && PublicEntityGuard.isEmptyPlaceholder(text)
            let isBrand = !node.isVisual && PublicEntityGuard.isPublicBrandOrOrganization(text)
            let geo: GeoGranularity? = (!node.isVisual && !protectedNodeIDs.contains(node.id) && GeoGranularityClassifier.isPureMacroRegion(text))
                ? .macroRegion
                : nil

            annotationsByNodeID[node.id] = NodeContentAnnotation(
                nodeID: node.id,
                labelScore: labelScores[node.id] ?? 0,
                isProtectedLabel: protectedNodeIDs.contains(node.id),
                labelPolicy: labelPolicies[node.id] ?? .unknown,
                isTableHeader: tableHeaderIDs.contains(node.id),
                governingLabelID: govInfo?.id,
                governingLabelText: govInfo?.text,
                governingLabelPolicy: govInfo?.policy ?? .unknown,
                isEmptyPlaceholder: isEmpty,
                isPublicBrand: isBrand,
                geoGranularity: geo,
                stitchedHeadID: headIDByNodeID[node.id] ?? node.id
            )
        }

        // 第 4 步：在图与缝合链上执行规则检测、细粒度住址检测、NER 语境增强与字段/列直驱（含三档仲裁）。
        let rawRuleOutcome = ruleEngine.detect(in: ocrLines, config: config)
        var fastMatches: [RuleMatch] = []
        var tierAMatches: [RuleMatch] = []
        var tierAMaskedHeadIDs: Set<GraphNodeID> = []
        var tierBPreSelectedHeadIDs: Set<GraphNodeID> = []
        var tierBSuggestionIDsByHeadID: [GraphNodeID: Set<SuggestionID>] = [:]

        // 建立 (lineIndex, range) -> GraphNodeID 快速反查表，用于给规则命中查反向治理标签。
        let nodesByLine = Dictionary(grouping: graph.nodes.values.filter { !$0.isVisual }) {
            $0.textFragment?.lineIndex ?? -1
        }

        func findOwningNode(lineIndex: Int, range: Range<String.Index>) -> GraphNodeID? {
            guard let candidates = nodesByLine[lineIndex] else { return nil }
            for node in candidates {
                guard let frag = node.textFragment else { continue }
                if range.lowerBound < frag.range.upperBound && frag.range.lowerBound < range.upperBound {
                    return node.id
                }
            }
            return nil
        }

        // 4a. 过滤与分级基础正则命中（处理 Git SHA/UUID、巧合 Luhn 订单号、特殊 IP、跨分区误拼）。
        for match in rawRuleOutcome.matches {
            // 跨不同空间分区的跨行长 Token 丢弃。
            if match.spans.count > 1 {
                let clusterIDs = Set(match.spans.compactMap { span -> Int? in
                    guard let owner = findOwningNode(lineIndex: span.lineIndex, range: span.range) else { return nil }
                    return graph.clusterByNodeID[owner]
                })
                if clusterIDs.count > 1 {
                    continue
                }
            }

            let primarySpan = match.spans.first
            let ownerID = primarySpan.flatMap { findOwningNode(lineIndex: $0.lineIndex, range: $0.range) }
            let ownerAnnotation = ownerID.flatMap { annotationsByNodeID[$0] }
            let headID = ownerAnnotation?.stitchedHeadID ?? ownerID
            let lineText = primarySpan.flatMap { linesByIndex[$0.lineIndex]?.text }

            // 规则按 Tier A / B / C 精准仲裁：
            if match.ruleID.hasPrefix("credential.high-entropy") {
                if PublicEntityGuard.isDevArtifact(
                    match.matchedText,
                    inLine: lineText,
                    governingLabel: ownerAnnotation?.governingLabelText
                ) {
                    continue
                }
            } else if match.ruleID == "financial.bank-card" {
                // 若治理标签明确是订单号/运单号/流水号 → Tier C 抑制！
                if case let .excluded(_, suppressesBankCard) = ownerAnnotation?.governingLabelPolicy,
                   suppressesBankCard
                {
                    continue
                }
                let hasBIN = PublicEntityGuard.hasKnownBankCardBIN(match.matchedText)
                let hasFinancialLabel: Bool = {
                    if case .sensitive(.financial) = ownerAnnotation?.governingLabelPolicy { return true }
                    return false
                }()
                if !hasBIN && !hasFinancialLabel {
                    // 无 BIN 前缀且无金融标签的巧合 Luhn 数字：降为 Tier B 未勾选建议项，绝不盲打！
                    let downgraded = RuleMatch(
                        ruleID: match.ruleID,
                        category: match.category,
                        source: match.source,
                        style: match.style,
                        reason: "疑似卡号（待确认）",
                        isEnabled: false,
                        spans: match.spans,
                        matchedText: match.matchedText
                    )
                    fastMatches.append(downgraded)
                    continue
                }
            } else if match.ruleID.hasPrefix("ip.") {
                guard let scope = PublicEntityGuard.classifyIPAddress(match.matchedText) else {
                    continue
                }
                switch scope {
                case .nonSensitive:
                    continue
                case .publicNetwork:
                    guard config.detectPublicIPAddresses else { continue }
                case .privateNetwork:
                    guard config.detectPrivateIPAddresses else { continue }
                }
            }

            let tier = classifyRuleTier(match: match)
            fastMatches.append(match)
            if tier == .tierA {
                tierAMatches.append(match)
                if let headID, let span = stitchedSpansByHeadID[headID] {
                    // 若整段逻辑文本基本被 Tier A 覆盖，则该槽位对 AI 渲染为 ⟦已遮罩·类别⟧。
                    if match.matchedText.count * 10 >= span.logicalText.count * 7 {
                        tierAMaskedHeadIDs.insert(headID)
                    }
                }
            } else if tier == .tierB, match.isEnabled, let headID {
                tierBPreSelectedHeadIDs.insert(headID)
                recordTierBSuggestionID(match: match, headID: headID, linesByIndex: linesByIndex, map: &tierBSuggestionIDsByHeadID)
            }
        }

        // 4b. 在缝合后的完整逻辑文本 `StitchedTextSpan.logicalText` 上运行细粒度住址识别 + 字段/列锚定直驱。
        for (headID, span) in stitchedSpansByHeadID {
            guard let annotation = annotationsByNodeID[headID],
                  !annotation.isProtectedLabel,
                  !annotation.isEmptyPlaceholder
            else {
                continue
            }

            // (1) 字段/表头治理直驱（仅响应敏感表，且遵守非敏感表/排除表/空值过滤及独立类别开关）。
            if case let .sensitive(category) = annotation.governingLabelPolicy,
               FieldLabelLexicon.isFieldEnabled(for: annotation.governingLabelText ?? "", category: category, in: config)
            {
                // 地址字段内若只是孤立宏观地名（如 "地址: 中国"），依然放行！
                let blockedByMacroGeo = (category == .address && GeoGranularityClassifier.isPureMacroRegion(span.logicalText))
                if !blockedByMacroGeo {
                    let lineSpans = span.lineSpans(
                        for: span.logicalText.startIndex ..< span.logicalText.endIndex,
                        in: graph,
                        ocrLinesByIndex: linesByIndex
                    )
                    if !lineSpans.isEmpty {
                        let labelTitle = annotation.governingLabelText ?? "结构字段"
                        let isTable = annotation.governingLabelID.map { tableHeaderIDs.contains($0) } ?? false
                        let ruleID = isTable ? "graph.table.\(category.rawValue)" : "graph.field.\(category.rawValue)"
                        let reason = isTable ? "\(labelTitle)列（图结构）" : "\(labelTitle)（图字段）"
                        let match = RuleMatch(
                            ruleID: ruleID,
                            category: category,
                            source: .rule(ruleID: ruleID),
                            style: config.resolvedStyle(for: category),
                            reason: reason,
                            isEnabled: true,
                            spans: lineSpans,
                            matchedText: span.logicalText
                        )
                        fastMatches.append(match)
                        if category == .credential || category == .idNumber {
                            tierAMatches.append(match)
                            tierAMaskedHeadIDs.insert(headID)
                        } else {
                            tierBPreSelectedHeadIDs.insert(headID)
                            recordTierBSuggestionID(match: match, headID: headID, linesByIndex: linesByIndex, map: &tierBSuggestionIDsByHeadID)
                        }
                        continue
                    }
                }
            }

            // (2) 跨行缝合文本上的细粒度完整住址检测（由「详细地址」独立开关控制，不与其他实体捆绑）。
            if config.detectAddresses {
                let fineRanges = GeoGranularityClassifier.findFineAddressRanges(in: span.logicalText)
                for fineRange in fineRanges {
                    let lineSpans = span.lineSpans(for: fineRange, in: graph, ocrLinesByIndex: linesByIndex)
                    guard !lineSpans.isEmpty else { continue }
                    let matchedText = String(span.logicalText[fineRange])
                    let match = RuleMatch(
                        ruleID: "geo.fine-address",
                        category: .address,
                        source: .rule(ruleID: "geo.fine-address"),
                        style: config.resolvedStyle(for: .address),
                        reason: "详细街道住址",
                        isEnabled: true,
                        spans: lineSpans,
                        matchedText: matchedText
                    )
                    fastMatches.append(match)
                    tierBPreSelectedHeadIDs.insert(headID)
                    recordTierBSuggestionID(match: match, headID: headID, linesByIndex: linesByIndex, map: &tierBSuggestionIDsByHeadID)
                }
            }
        }

        // 4c. 语境增强的 NLTagger NER（按人名 / 详细地址 / 组织机构独立开关分别过滤，彻底告别宏观地名与公共品牌盲打）。
        if config.enableNaturalLanguageNER,
           config.detectPersonNames || config.detectAddresses || config.detectOrganizations
        {
            let nerMatches = runContextAwareNER(
                graph: graph,
                stitchedSpansByHeadID: stitchedSpansByHeadID,
                annotationsByNodeID: annotationsByNodeID,
                linesByIndex: linesByIndex,
                config: config
            )
            for match in nerMatches {
                fastMatches.append(match)
                if match.isEnabled,
                   let firstSpan = match.spans.first,
                   let ownerID = findOwningNode(lineIndex: firstSpan.lineIndex, range: firstSpan.range)
                {
                    let headID = annotationsByNodeID[ownerID]?.stitchedHeadID ?? ownerID
                    tierBPreSelectedHeadIDs.insert(headID)
                    recordTierBSuggestionID(match: match, headID: headID, linesByIndex: linesByIndex, map: &tierBSuggestionIDsByHeadID)
                }
            }
        }

        // 第 5 步：全通道统一通过 LabelGuard 扣除受保护标签区间（硬门槛：标签命中率 = 0）。
        let guardedFastMatches = LabelGuard.filterMatches(
            fastMatches,
            protected: protectedIndex,
            ocrLinesByIndex: linesByIndex
        )
        let guardedTierAMatches = LabelGuard.filterMatches(
            tierAMatches,
            protected: protectedIndex,
            ocrLinesByIndex: linesByIndex
        )

        return RuleProjectionResult(
            annotationsByNodeID: annotationsByNodeID,
            protectedLabelIndex: protectedIndex,
            primaryBindings: primaryBindings,
            stitchedSpansByHeadID: stitchedSpansByHeadID,
            tableColumns: tableColumns,
            fastRuleMatches: guardedFastMatches,
            tierAMatches: guardedTierAMatches,
            tierAMaskedHeadIDs: tierAMaskedHeadIDs,
            tierBPreSelectedHeadIDs: tierBPreSelectedHeadIDs,
            tierBSuggestionIDsByHeadID: tierBSuggestionIDsByHeadID,
            invalidCustomRegexes: rawRuleOutcome.invalidCustomRegexes
        )
    }

    // MARK: - 标签倾向打分（内容分析层计算，不污染底层纯图）

    private static func computeLabelScore(
        node: TextGraphNode,
        fragment: TextFragment,
        policy: LabelPolicy,
        graph: ScreenTextGraph
    ) -> Float {
        let trimmed = fragment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }

        var score: Float = 0

        // 正向信号：字段词表、显式冒号、必填星号、浅灰→深色排版对比。
        let isKnownLabel = FieldLabelLexicon.isKnownFieldLabel(trimmed)
        if isKnownLabel {
            score += 0.58
        }
        if fragment.endsWithDelimiter {
            score += 0.38
        }
        if trimmed.hasSuffix("*") || trimmed.hasSuffix("＊") {
            score += 0.18
        }
        if let rightEdge = graph.tightestEdge(from: node.id, direction: .right),
           rightEdge.features.mutedToPrimaryContrast,
           !rightEdge.features.crossesBarrier
        {
            score += 0.18
        } else if let downEdge = graph.tightestEdge(from: node.id, direction: .down),
                  downEdge.features.mutedToPrimaryContrast,
                  !downEdge.features.crossesBarrier
        {
            score += 0.18
        }

        // 负向信号：明显属于值的数据形态（含 3 位以上连续数字、@、货币符号、长度过长、含句末标点）。
        if trimmed.contains("@") || trimmed.contains("¥") || trimmed.contains("$") || trimmed.contains("€") {
            score -= 0.55
        }
        let digitRunCount = trimmed.filter(\.isNumber).count
        if digitRunCount >= 3 {
            score -= 0.55
        }
        if trimmed.count > 18 {
            score -= 0.45
        }
        if trimmed.contains("。") || trimmed.contains("，") || trimmed.contains("！") || trimmed.contains("？") {
            score -= 0.40
        }
        if case .unknown = policy, !isKnownLabel, !fragment.endsWithDelimiter, trimmed.count <= 1 {
            score -= 0.25
        }

        return min(max(score, 0), 1)
    }

    // MARK: - 严格二维表格列探测（表单优先：绝不吞并 4 框双列 KV 或上下堆叠表单）

    private static func detectStrictTableColumns(
        graph: ScreenTextGraph,
        candidateLabelIDs: Set<GraphNodeID>,
        labelScores: [GraphNodeID: Float],
        labelPolicies: [GraphNodeID: LabelPolicy]
    ) -> (columns: [GraphTableColumn], headerIDs: Set<GraphNodeID>, cellNodeIDs: Set<GraphNodeID>) {
        // 按视觉行分组，寻找候选表头行：同一视觉行且同一分区内 ≥ 2 个标签节点，且不以冒号结尾（KV 通常带冒号或呈现奇偶交替）。
        var rowGroups: [Int: [GraphNodeID]] = [:]
        for nodeID in graph.orderedNodeIDs {
            guard let row = graph.visualRowByNodeID[nodeID] else { continue }
            rowGroups[row, default: []].append(nodeID)
        }

        var columns: [GraphTableColumn] = []
        var headerIDs: Set<GraphNodeID> = []
        var allCellIDs: Set<GraphNodeID> = []
        var nextHandleIndex = 1

        for row in rowGroups.keys.sorted() {
            let rowNodeIDs = rowGroups[row] ?? []
            guard rowNodeIDs.count >= 2 else { continue }
            // 表头行中，不能包含已经用 `inlineRight` 切出的冒号对。
            let hasInlinePair = rowNodeIDs.contains { id in
                graph.tightestEdge(from: id, direction: .inlineRight) != nil
            }
            guard !hasInlinePair else { continue }

            // 奇偶交替反误判守卫：如果该行本身呈现 [标签, 非标签, 标签, 非标签]（典型 4 框 / 6 框双列 KV），直接拒绝建表！
            let labelFlags = rowNodeIDs.map { (labelScores[$0] ?? 0) >= 0.55 }
            if rowNodeIDs.count >= 2, rowNodeIDs.count % 2 == 0 {
                let oddAreLabels = stride(from: 0, to: rowNodeIDs.count, by: 2).allSatisfy { labelFlags[$0] }
                let evenAreNonLabels = stride(from: 1, to: rowNodeIDs.count, by: 2).allSatisfy { !labelFlags[$0] }
                if oddAreLabels && evenAreNonLabels {
                    continue
                }
            }

            // 要求该行绝大多数节点都是非冒号短标签（占比 ≥ 75%，且无冒号结尾）。
            let labelCount = labelFlags.filter(\.self).count
            guard Float(labelCount) / Float(rowNodeIDs.count) >= 0.75 else { continue }
            let anyEndsColon = rowNodeIDs.contains { graph.nodes[$0]?.textFragment?.endsWithDelimiter == true }
            guard !anyEndsColon else { continue }
            // 已归属其他表格的节点不再重复建表。
            guard rowNodeIDs.allSatisfy({ !allCellIDs.contains($0) && !headerIDs.contains($0) }) else { continue }

            // 试沿每个表头节点向下递归收集数据列，同时检查是否属于「上下堆叠表单」（即下方每隔一行又出现标签行）。
            var candidateColumns: [(headerID: GraphNodeID, cells: [GraphNodeID])] = []
            var encounteredStackedLabelRow = false

            for headerID in rowNodeIDs {
                let rawDown = GraphWalkEngine.walkColumn(
                    from: headerID,
                    in: graph,
                    minWeight: 0.36,
                    maxDepth: 40,
                    shouldStopBefore: { nextID, _ in
                        // 遇到表头行或字段标签行即停止。
                        if headerIDs.contains(nextID) { return true }
                        return false
                    }
                )

                // 检查该列数据中是否混入大量标签（一旦混入 ≥ 35% 标签，或第 2 跳直接是标签行 → 说明是上下堆叠表单而非表格！）。
                if rawDown.count >= 2, (labelScores[rawDown[1]] ?? 0) >= 0.55 {
                    encounteredStackedLabelRow = true
                    break
                }
                let downLabelCount = rawDown.filter { (labelScores[$0] ?? 0) >= 0.55 }.count
                if !rawDown.isEmpty, Float(downLabelCount) / Float(rawDown.count) >= 0.35 {
                    encounteredStackedLabelRow = true
                    break
                }

                // 过滤出真正数据格（去掉尾部可能碰到的小计/标签）。
                var cleanCells: [GraphNodeID] = []
                for cellID in rawDown {
                    if (labelScores[cellID] ?? 0) >= 0.55 { break }
                    cleanCells.append(cellID)
                }
                candidateColumns.append((headerID, cleanCells))
            }

            guard !encounteredStackedLabelRow else { continue }

            // 严格准入：至少 2 列拥有 ≥ 2 个数据行，防止两行普通块被误判成表格。
            let qualifiedCols = candidateColumns.filter { $0.cells.count >= 2 }
            guard qualifiedCols.count >= 2 else { continue }

            for item in qualifiedCols {
                let headerText = graph.nodes[item.headerID]?.text ?? ""
                let policy = labelPolicies[item.headerID] ?? .unknown
                let handle = "c\(nextHandleIndex)"
                nextHandleIndex += 1
                columns.append(
                    GraphTableColumn(
                        handle: handle,
                        headerNodeID: item.headerID,
                        headerText: headerText,
                        headerPolicy: policy,
                        cellHeadNodeIDs: item.cells
                    )
                )
                headerIDs.insert(item.headerID)
                allCellIDs.formUnion(item.cells)
            }
        }

        return (columns, headerIDs, allCellIDs)
    }

    // MARK: - 反向治理标签查找

    private static func resolveGoverningLabel(
        for nodeID: GraphNodeID,
        directGoverning: [GraphNodeID: (labelID: GraphNodeID, weight: Float)],
        protectedNodeIDs: Set<GraphNodeID>,
        graph: ScreenTextGraph,
        labelPolicies: [GraphNodeID: LabelPolicy]
    ) -> (id: GraphNodeID, text: String, policy: LabelPolicy)? {
        if let direct = directGoverning[nodeID], let labelText = graph.nodes[direct.labelID]?.text {
            return (direct.labelID, labelText, labelPolicies[direct.labelID] ?? .unknown)
        }
        guard !protectedNodeIDs.contains(nodeID) else { return nil }

        // 若没有直接主绑定，则用图引擎沿最紧入边反向回溯 1–2 跳查治理标签。
        let reverseNeighbors = GraphWalkEngine.walkReverse(
            from: nodeID,
            in: graph,
            maxDepth: 2,
            minWeight: 0.48,
            shouldStopAt: { protectedNodeIDs.contains($0) }
        )
        for neighbor in reverseNeighbors where protectedNodeIDs.contains(neighbor.nodeID) {
            if let text = graph.nodes[neighbor.nodeID]?.text {
                return (neighbor.nodeID, text, labelPolicies[neighbor.nodeID] ?? .unknown)
            }
        }
        return nil
    }

    // MARK: - 语境增强的本地 NER（在缝合文本上运行，执行地理三级 + 公共品牌过滤 + 分数门控）

    private static func runContextAwareNER(
        graph: ScreenTextGraph,
        stitchedSpansByHeadID: [GraphNodeID: StitchedTextSpan],
        annotationsByNodeID: [GraphNodeID: NodeContentAnnotation],
        linesByIndex: [Int: OCRLine],
        config: RedactionConfig
    ) -> [RuleMatch] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]
        var matches: [RuleMatch] = []

        for (headID, span) in stitchedSpansByHeadID {
            guard let annotation = annotationsByNodeID[headID],
                  !annotation.isProtectedLabel,
                  !annotation.isEmptyPlaceholder
            else {
                continue
            }
            // 若该字段显式属于非敏感或排除策略（例如「国家」「城市」「部门」「手机型号」），不跑 NER 盲打。
            if case .nonSensitive = annotation.governingLabelPolicy {
                continue
            }
            if case .excluded = annotation.governingLabelPolicy {
                continue
            }

            let text = span.logicalText
            guard text.count >= 2 else { continue }

            tagger.string = text
            let fullRange = text.startIndex ..< text.endIndex
            applyLanguageFallbackIfNeeded(tagger: tagger, text: text, range: fullRange)

            tagger.enumerateTags(in: fullRange, unit: .word, scheme: .nameType, options: options) { tag, tokenRange in
                guard let tag else { return true }
                guard let cleanedRange = trimmedRange(tokenRange, in: text) else { return true }
                let candidate = String(text[cleanedRange])
                guard NaturalLanguageNERDetector.passesBasicCandidateFilter(candidate) else { return true }

                switch tag {
                case .placeName:
                    guard config.detectAddresses else { return true }
                    // 地理三级分级：国家/州/省/城市（macroRegion）一律跳过！
                    let granularity = GeoGranularityClassifier.classify(
                        candidate,
                        in: text,
                        governingLabelPolicy: annotation.governingLabelPolicy
                    )
                    switch granularity {
                    case .macroRegion:
                        return true
                    case .fineAddress:
                        let lineSpans = span.lineSpans(for: cleanedRange, in: graph, ocrLinesByIndex: linesByIndex)
                        guard !lineSpans.isEmpty else { return true }
                        matches.append(
                            RuleMatch(
                                ruleID: NaturalLanguageNERDetector.ruleID,
                                category: .address,
                                source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
                                style: config.resolvedStyle(for: .address),
                                reason: "详细地址（本地实体）",
                                isEnabled: true,
                                spans: lineSpans,
                                matchedText: candidate
                            )
                        )
                    case .poi:
                        // 地标/POI 仅作未勾选建议项，绝不盲打。
                        let lineSpans = span.lineSpans(for: cleanedRange, in: graph, ocrLinesByIndex: linesByIndex)
                        guard !lineSpans.isEmpty else { return true }
                        matches.append(
                            RuleMatch(
                                ruleID: NaturalLanguageNERDetector.ruleID,
                                category: .address,
                                source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
                                style: config.resolvedStyle(for: .address),
                                reason: "疑似地点（待确认）",
                                isEnabled: false,
                                spans: lineSpans,
                                matchedText: candidate
                            )
                        )
                    }

                case .organizationName:
                    guard config.detectOrganizations else { return true }
                    // 知名公共品牌/软件/银行默认豁免（Tier C），其余作为语境加分项或低分建议。
                    if PublicEntityGuard.isPublicBrandOrOrganization(candidate) {
                        return true
                    }
                    if GeoGranularityClassifier.isPureMacroRegion(candidate) {
                        return true
                    }
                    var score: Float = 0.50
                    if let gov = annotation.governingLabelText {
                        let norm = FieldLabelLexicon.normalize(gov)
                        if norm.contains("公司") || norm.contains("单位") || norm.contains("组织") || norm.contains("群") || norm.contains("company") || norm.contains("org") {
                            score += 0.30
                        }
                    }
                    let lineSpans = span.lineSpans(for: cleanedRange, in: graph, ocrLinesByIndex: linesByIndex)
                    guard !lineSpans.isEmpty else { return true }
                    matches.append(
                        RuleMatch(
                            ruleID: NaturalLanguageNERDetector.ruleID,
                            category: .organization,
                            source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
                            style: config.resolvedStyle(for: .organization),
                            reason: score >= 0.65 ? "组织机构（本地实体）" : "疑似机构（待确认）",
                            isEnabled: score >= 0.65,
                            spans: lineSpans,
                            matchedText: candidate
                        )
                    )

                case .personalName:
                    guard config.detectPersonNames else { return true }
                    // 排除误标为人名的公共品牌、宏观地名或字段标签词。
                    if PublicEntityGuard.isPublicBrandOrOrganization(candidate)
                        || GeoGranularityClassifier.isPureMacroRegion(candidate)
                        || FieldLabelLexicon.isKnownFieldLabel(candidate)
                    {
                        return true
                    }
                    var score: Float = 0.65
                    if case .sensitive(.personName) = annotation.governingLabelPolicy {
                        score += 0.30
                    }
                    let lineSpans = span.lineSpans(for: cleanedRange, in: graph, ocrLinesByIndex: linesByIndex)
                    guard !lineSpans.isEmpty else { return true }
                    matches.append(
                        RuleMatch(
                            ruleID: NaturalLanguageNERDetector.ruleID,
                            category: .personName,
                            source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
                            style: config.resolvedStyle(for: .personName),
                            reason: "人名（本地实体）",
                            isEnabled: score >= 0.65,
                            spans: lineSpans,
                            matchedText: candidate
                        )
                    )

                default:
                    break
                }
                return true
            }
        }

        return matches
    }

    // MARK: - 分档与辅助工具

    private static func classifyRuleTier(match: RuleMatch) -> SensitivityTier {
        if match.ruleID.hasPrefix("credential.")
            || match.ruleID == "id-number.cn-18"
            || match.ruleID == "email.standard"
            || match.ruleID == "phone.mobile"
            || match.ruleID == "financial.bank-card"
            || match.ruleID == "custom.keyword"
            || match.ruleID == "custom.regex"
        {
            return .tierA
        }
        return .tierB
    }

    private static func recordTierBSuggestionID(
        match: RuleMatch,
        headID: GraphNodeID,
        linesByIndex: [Int: OCRLine],
        map: inout [GraphNodeID: Set<SuggestionID>]
    ) {
        if match.spans.count == 1, let span = match.spans.first, let line = linesByIndex[span.lineIndex] {
            let id = RedactionMerger.stableTextID(
                category: match.category,
                lineIndex: span.lineIndex,
                lineText: line.text,
                range: span.range
            )
            map[headID, default: []].insert(id)
        }
    }

    private static func applyLanguageFallbackIfNeeded(
        tagger: NLTagger,
        text: String,
        range: Range<String.Index>
    ) {
        let containsCJK = text.unicodeScalars.contains { scalar in
            (0x4E00 ... 0x9FFF).contains(scalar.value)
                || (0x3400 ... 0x4DBF).contains(scalar.value)
                || (0xF900 ... 0xFAFF).contains(scalar.value)
        }
        let containsKanaOrHangul = text.unicodeScalars.contains { scalar in
            (0x3040 ... 0x30FF).contains(scalar.value)
                || (0xAC00 ... 0xD7AF).contains(scalar.value)
        }
        let dominant = tagger.dominantLanguage
        // 纯汉字短词（如 2 字中文姓名）易被 NLTagger 误判为不支持 `.nameType` 的繁体中文或日语，显式指定简体中文避免漏检。
        if containsCJK, !containsKanaOrHangul {
            if dominant != .simplifiedChinese {
                tagger.setLanguage(.simplifiedChinese, range: range)
            }
            return
        }
        if let dominant,
           NLTagger.availableTagSchemes(for: .word, language: dominant).contains(.nameType)
        {
            return
        }
        tagger.setLanguage(containsCJK ? .simplifiedChinese : .english, range: range)
    }

    private static func trimmedRange(_ range: Range<String.Index>, in text: String) -> Range<String.Index>? {
        var lower = min(max(range.lowerBound, text.startIndex), text.endIndex)
        var upper = min(max(range.upperBound, text.startIndex), text.endIndex)
        guard lower < upper else { return nil }
        while lower > text.startIndex, lower.samePosition(in: text) == nil {
            lower = text.unicodeScalars.index(before: lower)
        }
        while upper < text.endIndex, upper.samePosition(in: text) == nil {
            upper = text.unicodeScalars.index(after: upper)
        }
        guard lower < upper else { return nil }
        let trimSet = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        while lower < upper, text[lower].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            if text[prev].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? (lower ..< upper) : nil
    }
}
