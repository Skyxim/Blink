import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 零 Token 中文理由合成器

/// 根据节点的结构上下文与敏感类别零耗时合成简洁中文理由，彻底消除模型生成自然语言理由的 Token 开销。
public enum DecisionLabelSynthesizer {
    public static func synthesizeLabel(
        for node: RedactionCandidateNode,
        category: SensitiveCategory,
        confidence: Float,
        isPendingConfirmation: Bool
    ) -> String {
        let base: String
        switch node.structuralContext {
        case let .tableCell(_, _, columnHeader, _):
            let trimmedHeader = columnHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedHeader.isEmpty, !trimmedHeader.hasPrefix("C") || trimmedHeader.count > 3 {
                base = trimmedHeader.hasSuffix("列") ? trimmedHeader : "\(trimmedHeader)列"
            } else {
                base = "表格·\(shortCategoryName(category))"
            }

        case let .chat(role, isSenderName, _):
            if isSenderName {
                base = role == .incomingLeft ? "对方群昵称" : "本人昵称"
            } else {
                let speaker = switch role {
                case .incomingLeft: "对方消息"
                case .outgoingRight: "本人消息"
                case .systemCenter: "系统消息"
                }
                base = "\(speaker)·\(shortCategoryName(category))"
            }

        case let .keyValue(keyLabel):
            let trimmedKey = keyLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            base = trimmedKey.isEmpty ? shortCategoryName(category) : trimmedKey

        case .terminalOrCode:
            base = "终端·\(shortCategoryName(category))"

        case let .visual(roleDescription, _):
            switch roleDescription {
            case "left_avatar":
                base = "左侧对方头像"
            case "right_avatar":
                base = "右侧本人头像"
            case "face_photo":
                base = "照片人脸"
            case "barcode":
                base = "二维码或条码"
            default:
                base = shortCategoryName(category)
            }

        case .plain:
            base = shortCategoryName(category)
        }

        if isPendingConfirmation {
            let pct = Int((min(max(confidence, 0), 1) * 100).rounded())
            return "\(base)（待确认 \(pct)%）"
        }
        return base
    }

    public static func shortCategoryName(_ category: SensitiveCategory) -> String {
        switch category {
        case .face: "人脸头像"
        case .barcode: "二维码"
        case .personName: "人名"
        case .address: "地址"
        case .phone: "手机号"
        case .email: "邮箱"
        case .idNumber: "证件号"
        case .financial: "财务金额"
        case .credential: "凭证密钥"
        case .internalHost: "IP/主机"
        case .organization: "组织机构"
        case .custom: "敏感信息"
        }
    }
}

// MARK: - 确定性 O(1) 节点决策解析结果

/// `NodeDecisionResolver` 的输出汇总。
public struct NodeDecisionResolutionResult: Sendable, Equatable {
    /// 解析后生成的规范打码建议列表（含自动启用项、待人工确认软建议以及被 `.keep` 取消默认勾选的覆写项）。
    public let suggestions: [RedactionSuggestion]
    /// 经双重安全门禁校验通过、由 `.keep` 动作豁免的快速通道默认项稳定 ID。
    public let keptFastSuggestionIDs: Set<SuggestionID>
    /// 查表未命中而被安全丢弃的幻觉节点 ID。
    public let discardedNodeIDs: [CandidateNodeID]
    /// 是否触发了单次新增遮罩面积超过选区 60% 的熔断降级保护。
    public let areaCircuitBreakerTriggered: Bool

    public init(
        suggestions: [RedactionSuggestion],
        keptFastSuggestionIDs: Set<SuggestionID> = [],
        discardedNodeIDs: [CandidateNodeID] = [],
        areaCircuitBreakerTriggered: Bool = false
    ) {
        self.suggestions = suggestions
        self.keptFastSuggestionIDs = keptFastSuggestionIDs
        self.discardedNodeIDs = discardedNodeIDs
        self.areaCircuitBreakerTriggered = areaCircuitBreakerTriggered
    }
}

// MARK: - 确定性 O(1) 节点决策反查与安全阀解析器

/// 基于 `ScreenSceneGraph.candidatesByID` 与 `tableColumnsByID` 执行 O(1) 字典查表，
/// 实现 `@T1.Cc` 强制保表头展开、`.keep` 双重门禁、置信度分层、60% 大面积涂黑熔断与稳定 `SuggestionID` 派生。
public enum NodeDecisionResolver {
    /// 未提供自定义指令时允许自动启用的单批新增遮罩最大面积占比（超过则自动降级为待确认）。
    public static let maxAutoEnabledAreaRatio: CGFloat = 0.60

    public static func resolve(
        decisions: [NodeDecision],
        in sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine],
        engineID: EngineID,
        config: RedactionConfig,
        thresholdPolicy: DecisionThresholdPolicy = .default,
        allowsExplicitKeepOverride: Bool = false,
        hasCustomDirective: Bool = false,
        clipRect: PixelRect,
        existingEnabledArea: CGFloat = 0,
        forceAreaProtected: Bool = false
    ) -> NodeDecisionResolutionResult {
        guard !decisions.isEmpty else {
            return NodeDecisionResolutionResult(suggestions: [])
        }

        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })
        let source = DetectionSource.semantic(engineID: engineID.rawValue)

        // 1. O(1) 查表并展开 `@T1.Cc` 列级快捷引用（自动排除表头行）。
        var expandedDecisions: [(node: RedactionCandidateNode, decision: NodeDecision)] = []
        var discardedNodeIDs: [CandidateNodeID] = []

        for decision in decisions {
            if let columnDescriptor = sceneGraph.tableColumnsByID[decision.nodeID] {
                for cellID in columnDescriptor.cellNodeIDs {
                    guard let cellNode = sceneGraph.candidatesByID[cellID] else { continue }
                    let expanded = NodeDecision(
                        nodeID: cellID,
                        action: decision.action,
                        category: decision.category,
                        confidence: decision.confidence,
                        shortLabel: decision.shortLabel
                    )
                    expandedDecisions.append((cellNode, expanded))
                }
                continue
            }

            if let node = sceneGraph.candidatesByID[decision.nodeID] {
                expandedDecisions.append((node, decision))
            } else {
                discardedNodeIDs.append(decision.nodeID)
            }
        }

        // 2. 分流处理 `.keep` 豁免与 `.redact` 打码（含高敏红线与置信度分层）。
        var keptFastIDs: Set<SuggestionID> = []
        var keepSuggestions: [RedactionSuggestion] = []
        var redactSuggestions: [RedactionSuggestion] = []
        var seenIDs: Set<SuggestionID> = []

        for (node, decision) in expandedDecisions {
            let effectiveCategory = resolvedCategory(for: node, decisionCategory: decision.category)

            switch decision.action {
            case .keep:
                // Tier B 预选可由整页语义纠偏；非预选项仍必须存在用户显式保留指令。
                guard allowsExplicitKeepOverride || node.defaultFastEnabled else { continue }
                // 双重门禁（2）：高敏凭证、证件、金融/银行卡永不可被模型 `.keep` 豁免！
                guard effectiveCategory.sensitivityLevel != .high,
                      decision.category.sensitivityLevel != .high,
                      !looksLikeHighSensitivitySurface(node.surfaceText)
                else {
                    continue
                }

                if let keepSuggestion = makeSuggestion(
                    for: node,
                    category: effectiveCategory,
                    source: source,
                    config: config,
                    linesByIndex: linesByIndex,
                    clipRect: clipRect,
                    reason: decision.shortLabel ?? "按指令保留",
                    isEnabled: false
                ) {
                    keptFastIDs.insert(keepSuggestion.id)
                    if seenIDs.insert(keepSuggestion.id).inserted {
                        keepSuggestions.append(keepSuggestion)
                    }
                }

            case .redact:
                guard decision.confidence >= thresholdPolicy.candidateSuggestionThreshold else {
                    continue
                }
                let isAutoEnabled = decision.confidence >= thresholdPolicy.autoRedactThreshold
                let label = decision.shortLabel ?? DecisionLabelSynthesizer.synthesizeLabel(
                    for: node,
                    category: effectiveCategory,
                    confidence: decision.confidence,
                    isPendingConfirmation: !isAutoEnabled
                )

                if let suggestion = makeSuggestion(
                    for: node,
                    category: effectiveCategory,
                    source: source,
                    config: config,
                    linesByIndex: linesByIndex,
                    clipRect: clipRect,
                    reason: label,
                    isEnabled: isAutoEnabled
                ) {
                    if seenIDs.insert(suggestion.id).inserted {
                        redactSuggestions.append(suggestion)
                    }
                }
            }
        }

        // 3. 大面积涂黑熔断保护：无自定义指令时，若单次新增启用区域总面积超过选区 60%，全部降级为待人工确认。
        var circuitBreakerTriggered = false
        let clipArea = max(1, clipRect.rect.width * clipRect.rect.height)
        if !hasCustomDirective {
            let enabledArea = existingEnabledArea + computeEnabledArea(in: redactSuggestions)
            if forceAreaProtected || enabledArea / clipArea > maxAutoEnabledAreaRatio {
                circuitBreakerTriggered = true
                redactSuggestions = redactSuggestions.map { item in
                    guard item.isEnabled else { return item }
                    let downgradedReason: String
                    if let existing = item.reason, !existing.isEmpty {
                        downgradedReason = "\(existing)（面积保护·待确认）"
                    } else {
                        downgradedReason = "面积保护·待确认"
                    }
                    return RedactionSuggestion(
                        id: item.id,
                        regions: item.regions,
                        category: item.category,
                        source: item.source,
                        style: item.style,
                        reason: downgradedReason,
                        isEnabled: false
                    )
                }
            }
        }

        return NodeDecisionResolutionResult(
            suggestions: redactSuggestions + keepSuggestions,
            keptFastSuggestionIDs: keptFastIDs,
            discardedNodeIDs: discardedNodeIDs,
            areaCircuitBreakerTriggered: circuitBreakerTriggered
        )
    }

    // MARK: - 稳定 ID 派生与像素框外扩

    private static func makeSuggestion(
        for node: RedactionCandidateNode,
        category: SensitiveCategory,
        source: DetectionSource,
        config: RedactionConfig,
        linesByIndex: [Int: OCRLine],
        clipRect: PixelRect,
        reason: String,
        isEnabled: Bool
    ) -> RedactionSuggestion? {
        let style = config.resolvedStyle(for: category)

        switch node.kind {
        case .textSpan:
            let finalRegions = node.resolvedRegions
                .map { RedactionMerger.expandTextRect($0, lineHeight: node.referenceLineHeight, clipRect: clipRect) }
                .filter { !$0.isEmpty }
            guard !finalRegions.isEmpty else { return nil }

            let stableID: SuggestionID
            if let lineIdx = node.lineIndex,
               let line = linesByIndex[lineIdx],
               let range = node.textRange,
               range.lowerBound >= line.text.startIndex,
               range.upperBound <= line.text.endIndex
            {
                stableID = RedactionMerger.stableTextID(
                    category: category,
                    lineIndex: lineIdx,
                    lineText: line.text,
                    range: range
                )
            } else {
                // 兜底稳定 ID：使用视觉量化坐标或节点表层文本。
                stableID = RedactionMerger.stableVisualID(category: category, region: finalRegions[0])
            }

            return RedactionSuggestion(
                id: stableID,
                regions: finalRegions,
                category: category,
                source: source,
                style: style,
                reason: reason,
                isEnabled: isEnabled
            )

        case .faceAnchor, .barcodeAnchor, .graphicAnchor:
            let clippedRegions = node.resolvedRegions
                .map { PixelRect($0.rect.intersection(clipRect.rect)) }
                .filter { !$0.isEmpty }
            guard let primaryRegion = clippedRegions.first else { return nil }

            let stableID = RedactionMerger.stableVisualID(category: category, region: primaryRegion)
            return RedactionSuggestion(
                id: stableID,
                regions: clippedRegions,
                category: category,
                source: source,
                style: style,
                reason: reason,
                isEnabled: isEnabled
            )

        case .tableColumn:
            return nil
        }
    }

    private static func resolvedCategory(
        for node: RedactionCandidateNode,
        decisionCategory: SensitiveCategory
    ) -> SensitiveCategory {
        switch node.kind {
        case .faceAnchor, .graphicAnchor:
            return .face
        case .barcodeAnchor:
            return .barcode
        case .textSpan, .tableColumn:
            return decisionCategory
        }
    }

    private static func looksLikeHighSensitivitySurface(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if RedactionValidators.isValidChineseIDCard(trimmed) || RedactionValidators.isValidBankCard(trimmed) {
            return true
        }
        if trimmed.hasPrefix("sk-") || trimmed.hasPrefix("ghp_") || trimmed.hasPrefix("gho_") || trimmed.hasPrefix("AKIA") || trimmed.hasPrefix("eyJ") {
            return true
        }
        return RedactionValidators.isHighEntropyToken(trimmed)
    }

    static func computeEnabledArea(in suggestions: [RedactionSuggestion]) -> CGFloat {
        var totalArea: CGFloat = 0
        for item in suggestions where item.isEnabled {
            for rect in item.regions {
                totalArea += rect.rect.width * rect.rect.height
            }
        }
        return totalArea
    }
}
