import CoreGraphics
import Foundation
import BlinkCore

/// `DecisionVerifier` 输出结果（含最终建议、AI `keep` 取消的 Tier B 预选 ID、丢弃的幻觉 ID 与面积熔断标志）。
public struct VerifiedDecisionResult: Sendable, Equatable {
    public let suggestions: [RedactionSuggestion]
    /// 经 AI `keep` 纠偏取消勾选的快速通道建议 ID（含 Tier B 误报纠偏与用户显式保留）。
    public let cancelledFastSuggestionIDs: Set<SuggestionID>
    /// 校验未通过而丢弃的无效槽位编号。
    public let discardedSlotIDs: [Int]
    /// 通过图邻域漂移修复找回的片段数量。
    public let repairedDriftCount: Int
    /// 是否触发 60% 面积熔断。
    public let areaCircuitBreakerTriggered: Bool

    public init(
        suggestions: [RedactionSuggestion],
        cancelledFastSuggestionIDs: Set<SuggestionID> = [],
        discardedSlotIDs: [Int] = [],
        repairedDriftCount: Int = 0,
        areaCircuitBreakerTriggered: Bool = false
    ) {
        self.suggestions = suggestions
        self.cancelledFastSuggestionIDs = cancelledFastSuggestionIDs
        self.discardedSlotIDs = discardedSlotIDs
        self.repairedDriftCount = repairedDriftCount
        self.areaCircuitBreakerTriggered = areaCircuitBreakerTriggered
    }
}

/// L3–L5 关系感知回查与终局守卫校验器：
/// - L3：严格校验编号必须落在 `AIProjection.slotsByID`，或属于当前实际发送过的原始后备行
///   （受保护标签无编号，天然免疫）；
/// - L4：`spans.text` 原文交叉校验 + 沿 `ScreenTextGraph` 1 跳邻域修复编号漂移；
/// - L5：AI `keep` 对 Tier B 预选纠偏 + `LabelGuard` / 地理守卫 / 公共实体守卫 / 类型形态校验 / 60% 面积熔断；
/// - 通过 `StitchedTextSpan.sourceMap` 自动将跨行逻辑区间反投影为原图 1~N 个精确像素框。
public enum DecisionVerifier {
    public static let maxAutoEnabledAreaRatio: CGFloat = 0.60

    public static func verify(
        envelope: ParsedDecisionEnvelope,
        projection: AIProjection,
        graph: ScreenTextGraph,
        ruleResult: RuleProjectionResult,
        ocrLines: [OCRLine],
        engineID: EngineID,
        config: RedactionConfig,
        thresholdPolicy: DecisionThresholdPolicy = .default,
        allowsExplicitKeepOverride: Bool = false,
        customDirective: String? = nil,
        clipRect: PixelRect,
        existingEnabledArea: CGFloat = 0,
        forceAreaProtected: Bool = false
    ) -> VerifiedDecisionResult {
        guard !envelope.isEmpty else {
            return VerifiedDecisionResult(suggestions: [])
        }
        guard envelope.parseStatus.isUsable else {
            return VerifiedDecisionResult(suggestions: [])
        }

        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })
        let sentRawLineIndices = projection.rawFallbackLineIndices
        let source = DetectionSource.semantic(engineID: engineID.rawValue)
        let hasCustomDirective = customDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let directiveLower = (customDirective ?? "").lowercased()
        let directiveExplicitlyMentionsGeo = directiveLower.contains("国家") || directiveLower.contains("地区") || directiveLower.contains("城市") || directiveLower.contains("country") || directiveLower.contains("city") || directiveLower.contains("state")
        let directiveExplicitlyMentionsBrand = directiveLower.contains("品牌") || directiveLower.contains("软件") || directiveLower.contains("平台") || directiveLower.contains("brand") || directiveLower.contains("logo")
        let directiveExplicitlyMentionsPrivateIP = directiveLower.contains("内网") || directiveLower.contains("私有") || directiveLower.contains("私网") || directiveLower.contains("局域网") || directiveLower.contains("private") || directiveLower.contains("lan")
        let directiveExplicitlyMentionsPublicIP = directiveLower.contains("公网") || directiveLower.contains("外网") || directiveLower.contains("public ip") || directiveLower.contains("所有ip") || directiveLower.contains("全部ip")

        var suggestions: [RedactionSuggestion] = []
        var cancelledFastIDs: Set<SuggestionID> = []
        var discardedSlotIDs: [Int] = []
        var repairedDriftCount = 0
        var seenIDs: Set<SuggestionID> = []

        // 1. 处理 `keep` 纠偏与豁免：
        // - Tier B 预选槽位 `[#n*]` 允许 AI 基于整页语境纠偏降级（无需用户显式写「保留」）；
        // - 视觉锚点与其他项目仍需用户显式保留指令，且高敏 Tier A 永不可被 `keep` 豁免。
        let keepSet = Set(envelope.keepSlotIDs)
        var rawKeepLineIndices: Set<Int> = []
        for keepID in keepSet {
            guard let slot = projection.slotsByID[keepID] else {
                if let lineIndex = AIInputCompletenessValidator.lineIndex(forRawLineID: keepID),
                   sentRawLineIndices.contains(lineIndex)
                {
                    rawKeepLineIndices.insert(lineIndex)
                } else {
                    discardedSlotIDs.append(keepID)
                }
                continue
            }
            if slot.isPreSelectedTierB {
                if let fastIDs = ruleResult.tierBSuggestionIDsByHeadID[slot.headNodeID] {
                    cancelledFastIDs.formUnion(fastIDs)
                }
            } else if allowsExplicitKeepOverride, !slot.isVisual {
                if let fastIDs = ruleResult.tierBSuggestionIDsByHeadID[slot.headNodeID] {
                    cancelledFastIDs.formUnion(fastIDs)
                }
            }
        }

        // 原始后备行的 keep 取消同 lineIndex 的快速通道建议（按规则 span 精确重建稳定 ID）。
        for lineIndex in rawKeepLineIndices {
            for match in ruleResult.fastRuleMatches {
                for span in match.spans where span.lineIndex == lineIndex {
                    guard let line = linesByIndex[lineIndex] else { continue }
                    let id = RedactionMerger.stableTextID(
                        category: match.category,
                        lineIndex: lineIndex,
                        lineText: line.text,
                        range: span.range
                    )
                    cancelledFastIDs.insert(id)
                }
            }
        }

        // 2. 展开表格列句柄 `columns`（表头永不在 `col.slotIDs` 内）。
        var combinedSlotHits = envelope.slotHits.filter { hit in
            if let lineIndex = AIInputCompletenessValidator.lineIndex(forRawLineID: hit.slotID) {
                return !sentRawLineIndices.contains(lineIndex)
            }
            return true
        }
        for colHit in envelope.columnHits {
            guard let col = projection.columnsByHandle[colHit.handle] else { continue }
            let resolvedCategory: SensitiveCategory = {
                if let explicit = colHit.category { return explicit }
                if case let .sensitive(policyCat) = col.headerPolicy { return policyCat }
                return .custom
            }()
            for slotID in col.slotIDs where !keepSet.contains(slotID) {
                combinedSlotHits.append(.init(slotID: slotID, category: resolvedCategory, confidence: colHit.confidence))
            }
        }

        // 3. 校验整槽位命中（L3 + L5 确定性守卫）。
        for hit in combinedSlotHits {
            guard !keepSet.contains(hit.slotID) else { continue }
            guard let slot = projection.slotsByID[hit.slotID] else {
                discardedSlotIDs.append(hit.slotID)
                continue
            }
            // 受保护标签硬拒绝（双重保险）。
            if ruleResult.protectedLabelIndex.isNodeProtected(slot.headNodeID) {
                discardedSlotIDs.append(hit.slotID)
                continue
            }

            if slot.isVisual {
                let effectiveCategory: SensitiveCategory = (slot.visualKind == .barcode) ? .barcode : .face
                guard let suggestion = makeVisualSuggestion(
                    slot: slot,
                    category: effectiveCategory,
                    confidence: hit.confidence,
                    source: source,
                    config: config,
                    thresholdPolicy: thresholdPolicy,
                    clipRect: clipRect
                ) else {
                    continue
                }
                if seenIDs.insert(suggestion.id).inserted {
                    suggestions.append(suggestion)
                }
                continue
            }

            guard let stitched = slot.stitchedSpan else { continue }
            let rawText = stitched.logicalText

            // L5 确定性守卫：宏观地名、公共品牌、IP 范围开关、空值占位与类型形态核验。
            if !passesSemanticGuards(
                text: rawText,
                category: hit.category,
                config: config,
                allowGeoOverride: directiveExplicitlyMentionsGeo,
                allowBrandOverride: directiveExplicitlyMentionsBrand,
                allowPrivateIPOverride: directiveExplicitlyMentionsPrivateIP,
                allowPublicIPOverride: directiveExplicitlyMentionsPublicIP
            ) {
                continue
            }

            var confidence = hit.confidence
            if !passesCategoryShapeSanity(text: rawText, category: hit.category) {
                confidence = min(confidence, thresholdPolicy.autoRedactThreshold - 0.05)
            }

            let rawLineSpans = stitched.lineSpans(
                for: rawText.startIndex ..< rawText.endIndex,
                in: graph,
                ocrLinesByIndex: linesByIndex
            )
            guard let suggestion = makeTextSuggestion(
                lineSpans: rawLineSpans,
                matchedText: rawText,
                slot: slot,
                category: hit.category,
                confidence: confidence,
                source: source,
                config: config,
                thresholdPolicy: thresholdPolicy,
                protected: ruleResult.protectedLabelIndex,
                linesByIndex: linesByIndex,
                clipRect: clipRect
            ) else {
                continue
            }
            if seenIDs.insert(suggestion.id).inserted {
                suggestions.append(suggestion)
            }
        }

        // 4. 处理原始 OCR 后备行整行命中。
        for hit in envelope.slotHits {
            guard let rawLineIndex = AIInputCompletenessValidator.lineIndex(forRawLineID: hit.slotID),
                  sentRawLineIndices.contains(rawLineIndex)
            else { continue }
            guard let lineIndex = AIInputCompletenessValidator.lineIndex(forRawLineID: hit.slotID),
                  sentRawLineIndices.contains(lineIndex),
                  let line = linesByIndex[lineIndex],
                  passesSemanticGuards(
                      text: line.text,
                      category: hit.category,
                      config: config,
                      allowGeoOverride: directiveExplicitlyMentionsGeo,
                      allowBrandOverride: directiveExplicitlyMentionsBrand,
                      allowPrivateIPOverride: directiveExplicitlyMentionsPrivateIP,
                      allowPublicIPOverride: directiveExplicitlyMentionsPublicIP
                  )
            else {
                discardedSlotIDs.append(hit.slotID)
                continue
            }

            var confidence = hit.confidence
            if !passesCategoryShapeSanity(text: line.text, category: hit.category) {
                confidence = min(confidence, thresholdPolicy.autoRedactThreshold - 0.05)
            }
            let rawSuggestion = makeRawLineSuggestion(
                line: line,
                category: hit.category,
                confidence: confidence,
                source: source,
                config: config,
                thresholdPolicy: thresholdPolicy,
                protected: ruleResult.protectedLabelIndex,
                linesByIndex: linesByIndex,
                clipRect: clipRect
            )
            if let suggestion = rawSuggestion, seenIDs.insert(suggestion.id).inserted {
                suggestions.append(suggestion)
            }
        }

        // 5. 校验局部子片段命中 `spans`（L4 原文交叉校验 + 图邻域漂移修复 + L5 守卫）。
        for spanHit in envelope.spanHits {
            let trimmedTarget = spanHit.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTarget.isEmpty else { continue }

            if let rawLineID = spanHit.slotID,
               let rawLineIndex = AIInputCompletenessValidator.lineIndex(forRawLineID: rawLineID),
               sentRawLineIndices.contains(rawLineIndex)
            {
                guard let line = linesByIndex[rawLineIndex],
                      let range = TextNormalizer.findAllMatches(
                          of: trimmedTarget,
                          in: line.text,
                          stripWhitespace: false
                      ).first ?? TextNormalizer.findAllMatches(
                          of: trimmedTarget,
                          in: line.text,
                          stripWhitespace: true
                      ).first,
                      passesSemanticGuards(
                          text: String(line.text[range]),
                          category: spanHit.category,
                          config: config,
                          allowGeoOverride: directiveExplicitlyMentionsGeo,
                          allowBrandOverride: directiveExplicitlyMentionsBrand,
                          allowPrivateIPOverride: directiveExplicitlyMentionsPrivateIP,
                          allowPublicIPOverride: directiveExplicitlyMentionsPublicIP
                      )
                else {
                    discardedSlotIDs.append(rawLineID)
                    continue
                }

                let actualMatched = String(line.text[range])
                var confidence = min(spanHit.confidence, 0.60)
                if !passesCategoryShapeSanity(text: actualMatched, category: spanHit.category) {
                    confidence = min(confidence, thresholdPolicy.autoRedactThreshold - 0.05)
                }
                let lineSpans = [LineSpan(lineIndex: rawLineIndex, range: range)]
                if let suggestion = makeTextSuggestion(
                    lineSpans: lineSpans,
                    matchedText: actualMatched,
                    slot: nil,
                    category: spanHit.category,
                    confidence: confidence,
                    source: source,
                    config: config,
                    thresholdPolicy: thresholdPolicy,
                    protected: ruleResult.protectedLabelIndex,
                    linesByIndex: linesByIndex,
                    clipRect: clipRect
                ), seenIDs.insert(suggestion.id).inserted {
                    suggestions.append(suggestion)
                }
                continue
            }

            guard let resolved = locateSpanWithGraphDriftRepair(
                spanHit: spanHit,
                trimmedText: trimmedTarget,
                projection: projection,
                graph: graph
            ) else {
                if let id = spanHit.slotID {
                    discardedSlotIDs.append(id)
                }
                continue
            }

            if keepSet.contains(resolved.slot.slotID) { continue }
            if ruleResult.protectedLabelIndex.isNodeProtected(resolved.slot.headNodeID) { continue }

            if resolved.wasRepaired {
                repairedDriftCount += 1
            }

            let actualMatched = String(resolved.stitched.logicalText[resolved.logicalRange])
            if !passesSemanticGuards(
                text: actualMatched,
                category: spanHit.category,
                config: config,
                allowGeoOverride: directiveExplicitlyMentionsGeo,
                allowBrandOverride: directiveExplicitlyMentionsBrand,
                allowPrivateIPOverride: directiveExplicitlyMentionsPrivateIP,
                allowPublicIPOverride: directiveExplicitlyMentionsPublicIP
            ) {
                continue
            }

            var confidence = resolved.wasRepaired ? min(spanHit.confidence, 0.60) : spanHit.confidence
            if !passesCategoryShapeSanity(text: actualMatched, category: spanHit.category) {
                confidence = min(confidence, thresholdPolicy.autoRedactThreshold - 0.05)
            }

            let rawLineSpans = resolved.stitched.lineSpans(
                for: resolved.logicalRange,
                in: graph,
                ocrLinesByIndex: linesByIndex
            )
            guard let suggestion = makeTextSuggestion(
                lineSpans: rawLineSpans,
                matchedText: actualMatched,
                slot: resolved.slot,
                category: spanHit.category,
                confidence: confidence,
                source: source,
                config: config,
                thresholdPolicy: thresholdPolicy,
                protected: ruleResult.protectedLabelIndex,
                linesByIndex: linesByIndex,
                clipRect: clipRect
            ) else {
                continue
            }
            if seenIDs.insert(suggestion.id).inserted {
                suggestions.append(suggestion)
            }
        }

        // 6. 60% 大面积涂黑熔断保护（无自定义指令时生效）。
        var circuitBreakerTriggered = false
        let clipArea = max(1, clipRect.rect.width * clipRect.rect.height)
        if !hasCustomDirective {
            let enabledArea = existingEnabledArea + computeEnabledArea(in: suggestions)
            if forceAreaProtected || enabledArea / clipArea > maxAutoEnabledAreaRatio {
                circuitBreakerTriggered = true
                suggestions = suggestions.map { item in
                    guard item.isEnabled else { return item }
                    let base = item.reason ?? "AI 语义"
                    return RedactionSuggestion(
                        id: item.id,
                        regions: item.regions,
                        category: item.category,
                        source: item.source,
                        style: item.style,
                        reason: "\(base)（面积保护·待确认）",
                        isEnabled: false
                    )
                }
            }
        }

        return VerifiedDecisionResult(
            suggestions: suggestions,
            cancelledFastSuggestionIDs: cancelledFastIDs,
            discardedSlotIDs: discardedSlotIDs,
            repairedDriftCount: repairedDriftCount,
            areaCircuitBreakerTriggered: circuitBreakerTriggered
        )
    }

    // MARK: - L4 原文交叉校验 + 图邻域漂移修复

    private struct LocatedSpan {
        let slot: AIProjectedSlot
        let stitched: StitchedTextSpan
        let logicalRange: Range<String.Index>
        let wasRepaired: Bool
    }

    private static func locateSpanWithGraphDriftRepair(
        spanHit: ParsedSpanDecision,
        trimmedText: String,
        projection: AIProjection,
        graph: ScreenTextGraph
    ) -> LocatedSpan? {
        // 1. 优先在指定槽位原文中查找。
        if let slotID = spanHit.slotID,
           let slot = projection.slotsByID[slotID],
           let stitched = slot.stitchedSpan,
           let range = TextNormalizer.findAllMatches(of: trimmedText, in: stitched.logicalText, stripWhitespace: false).first
               ?? TextNormalizer.findAllMatches(of: trimmedText, in: stitched.logicalText, stripWhitespace: true).first
        {
            return LocatedSpan(slot: slot, stitched: stitched, logicalRange: range, wasRepaired: false)
        }

        // 2. 编号漂移修复：沿图上 1 跳邻接节点查找唯一匹配的槽位。
        if let slotID = spanHit.slotID, let slot = projection.slotsByID[slotID] {
            let neighborNodeIDs = GraphWalkEngine.neighbors(of: slot.headNodeID, in: graph, maxHops: 1, minWeight: 0.25)
            var candidateMatches: [LocatedSpan] = []
            var checkedSlots: Set<Int> = [slotID]

            for neighborNode in neighborNodeIDs {
                guard let neighborSlotID = projection.slotIDByHeadNodeID[neighborNode],
                      checkedSlots.insert(neighborSlotID).inserted,
                      let neighborSlot = projection.slotsByID[neighborSlotID],
                      let stitched = neighborSlot.stitchedSpan,
                      let range = TextNormalizer.findAllMatches(of: trimmedText, in: stitched.logicalText, stripWhitespace: false).first
                else {
                    continue
                }
                candidateMatches.append(LocatedSpan(slot: neighborSlot, stitched: stitched, logicalRange: range, wasRepaired: true))
            }

            if candidateMatches.count == 1, let unique = candidateMatches.first {
                return unique
            }
        }

        // 3. 无编号原文兜底：全局所有槽位中仅当存在唯一匹配时采用（降级为待确认）。
        if spanHit.slotID == nil, trimmedText.count >= 2 {
            var globalMatches: [LocatedSpan] = []
            for slot in projection.slotsByID.values {
                guard let stitched = slot.stitchedSpan,
                      let range = TextNormalizer.findAllMatches(of: trimmedText, in: stitched.logicalText, stripWhitespace: false).first
                else {
                    continue
                }
                globalMatches.append(LocatedSpan(slot: slot, stitched: stitched, logicalRange: range, wasRepaired: true))
                if globalMatches.count > 1 { break }
            }
            if globalMatches.count == 1, let unique = globalMatches.first {
                return unique
            }
        }

        return nil
    }

    // MARK: - L5 确定性守卫

    private static func passesSemanticGuards(
        text: String,
        category: SensitiveCategory,
        config: RedactionConfig,
        allowGeoOverride: Bool,
        allowBrandOverride: Bool,
        allowPrivateIPOverride: Bool,
        allowPublicIPOverride: Bool
    ) -> Bool {
        if PublicEntityGuard.isEmptyPlaceholder(text) {
            return false
        }
        if category == .address, !allowGeoOverride, GeoGranularityClassifier.isPureMacroRegion(text) {
            return false
        }
        if category == .organization, !allowBrandOverride, PublicEntityGuard.isPublicBrandOrOrganization(text) {
            return false
        }
        // IP 地址范围守卫：严格尊重「公网 IP」与「内网/私有 IP」分离开关，避免 AI 越权打码已关闭的内网/回环 IP。
        if let ipScope = PublicEntityGuard.classifyIPAddress(text) {
            switch ipScope {
            case .nonSensitive:
                return false
            case .privateNetwork:
                if !config.detectPrivateIPAddresses && !allowPrivateIPOverride {
                    return false
                }
            case .publicNetwork:
                if !config.detectPublicIPAddresses && !allowPublicIPOverride {
                    return false
                }
            }
        }
        return true
    }

    private static func passesCategoryShapeSanity(text: String, category: SensitiveCategory) -> Bool {
        switch category {
        case .email:
            return text.contains("@")
        case .phone:
            return text.filter(\.isNumber).count >= 5
        case .idNumber:
            return text.filter { $0.isNumber || $0.isLetter }.count >= 6
        default:
            return true
        }
    }

    // MARK: - 建议生成与多行 sourceMap 反投影

    private static func makeRawLineSuggestion(
        line: OCRLine,
        category: SensitiveCategory,
        confidence: Float,
        source: DetectionSource,
        config: RedactionConfig,
        thresholdPolicy: DecisionThresholdPolicy,
        protected: ProtectedLabelIndex,
        linesByIndex: [Int: OCRLine],
        clipRect: PixelRect
    ) -> RedactionSuggestion? {
        let spans = [LineSpan(lineIndex: line.index, range: line.text.startIndex ..< line.text.endIndex)]
        return makeTextSuggestion(
            lineSpans: spans,
            matchedText: line.text,
            slot: nil,
            category: category,
            confidence: confidence,
            source: source,
            config: config,
            thresholdPolicy: thresholdPolicy,
            protected: protected,
            linesByIndex: linesByIndex,
            clipRect: clipRect
        )
    }

    private static func makeTextSuggestion(
        lineSpans: [LineSpan],
        matchedText: String,
        slot: AIProjectedSlot?,
        category: SensitiveCategory,
        confidence: Float,
        source: DetectionSource,
        config: RedactionConfig,
        thresholdPolicy: DecisionThresholdPolicy,
        protected: ProtectedLabelIndex,
        linesByIndex: [Int: OCRLine],
        clipRect: PixelRect
    ) -> RedactionSuggestion? {
        guard confidence >= thresholdPolicy.candidateSuggestionThreshold else { return nil }

        // 统一通过 LabelGuard 扣除受保护标签区间。
        let tempMatch = RuleMatch(
            ruleID: "ai.verified",
            category: category,
            source: source,
            style: config.resolvedStyle(for: category),
            reason: "",
            isEnabled: confidence >= thresholdPolicy.autoRedactThreshold,
            spans: lineSpans,
            matchedText: matchedText
        )
        let guarded = LabelGuard.filterMatches([tempMatch], protected: protected, ocrLinesByIndex: linesByIndex)
        guard let cleanMatch = guarded.first, !cleanMatch.spans.isEmpty else { return nil }

        var finalRegions: [PixelRect] = []
        for span in cleanMatch.spans {
            guard let line = linesByIndex[span.lineIndex] else { continue }
            let rects = line.pixelRects(for: span.range).filter { !$0.isEmpty }
            for rect in rects {
                let expanded = RedactionMerger.expandTextRect(rect, lineHeight: line.bounds.rect.height, clipRect: clipRect)
                if !expanded.isEmpty {
                    finalRegions.append(expanded)
                }
            }
        }
        guard !finalRegions.isEmpty else { return nil }

        let isEnabled = confidence >= thresholdPolicy.autoRedactThreshold
        let baseLabel: String = {
            if let label = slot?.governingLabelText, !label.isEmpty {
                return label
            }
            return DecisionLabelSynthesizer.shortCategoryName(category)
        }()
        let reason = isEnabled ? baseLabel : "\(baseLabel)（待确认）"

        let stableID: SuggestionID
        if cleanMatch.spans.count == 1, let only = cleanMatch.spans.first, let line = linesByIndex[only.lineIndex] {
            stableID = RedactionMerger.stableTextID(
                category: category,
                lineIndex: only.lineIndex,
                lineText: line.text,
                range: only.range
            )
        } else {
            let sig = cleanMatch.spans.map { span -> String in
                guard let line = linesByIndex[span.lineIndex] else { return "\(span.lineIndex)" }
                let s = line.text.utf16.distance(from: line.text.startIndex, to: span.range.lowerBound)
                let e = line.text.utf16.distance(from: line.text.startIndex, to: span.range.upperBound)
                return "\(span.lineIndex):\(s)-\(e)"
            }.joined(separator: "|")
            stableID = RedactionMerger.stableID(prefix: "txt", payload: "stitched|\(category.rawValue)|\(sig)")
        }

        return RedactionSuggestion(
            id: stableID,
            regions: finalRegions,
            category: category,
            source: source,
            style: config.resolvedStyle(for: category),
            reason: reason,
            isEnabled: isEnabled
        )
    }

    private static func makeVisualSuggestion(
        slot: AIProjectedSlot,
        category: SensitiveCategory,
        confidence: Float,
        source: DetectionSource,
        config: RedactionConfig,
        thresholdPolicy: DecisionThresholdPolicy,
        clipRect: PixelRect
    ) -> RedactionSuggestion? {
        guard confidence >= thresholdPolicy.candidateSuggestionThreshold else { return nil }
        let clipped = slot.resolvedRegions
            .map { PixelRect($0.rect.intersection(clipRect.rect)) }
            .filter { !$0.isEmpty }
        guard !clipped.isEmpty else { return nil }

        let isEnabled = confidence >= thresholdPolicy.autoRedactThreshold
        let reason = slot.visualKind == .barcode ? "二维码或条码" : "人脸或头像"
        let unionRect = clipped.dropFirst().reduce(clipped[0].rect) { $0.union($1.rect) }
        let id = RedactionMerger.stableVisualID(category: category, region: PixelRect(unionRect))
        return RedactionSuggestion(
            id: id,
            regions: clipped,
            category: category,
            source: source,
            style: config.resolvedStyle(for: category),
            reason: isEnabled ? reason : "\(reason)（待确认）",
            isEnabled: isEnabled
        )
    }

    static func computeEnabledArea(in suggestions: [RedactionSuggestion]) -> CGFloat {
        var area: CGFloat = 0
        for item in suggestions where item.isEnabled {
            for rect in item.regions {
                area += rect.rect.width * rect.rect.height
            }
        }
        return area
    }
}
