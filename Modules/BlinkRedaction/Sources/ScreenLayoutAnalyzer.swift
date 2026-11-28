import CoreGraphics
import Foundation
import BlinkCore
import NaturalLanguage

/// 轻量纯 Swift 几何版面分析器（目标 `< 5 ms`，`> 400` 行超密文本走快速线性降级路径守住 `< 15 ms`）。
/// 将平面的 Vision `OCRLine` 与 `[VisualDetection]` 还原为包含分栏、表格、键值表单、聊天气泡与视觉锚点绑定的 `ScreenSceneGraph`。
public enum ScreenLayoutAnalyzer {
    /// 超过该行数阈值时自动切换至快速线性降级路径，守住亚秒级延迟预算。
    public static let denseTextFastPathThreshold = 400

    /// 执行几何版面分析与细粒度候选节点切分，产出确定性的 `ScreenSceneGraph`。
    public static func analyze(
        ocrLines: [OCRLine],
        visualDetections: [VisualDetection],
        highSensitivityMatches: [RuleMatch] = [],
        fastRuleMatches: [RuleMatch] = [],
        imageSize: CGSize,
        cropRect: PixelRect,
        hasCustomDirective: Bool = false
    ) -> ScreenSceneGraph {
        let preprocessed = PlaceholderPreprocessor.preprocess(
            ocrLines: ocrLines,
            ruleMatches: highSensitivityMatches
        )
        let maskedByIndex = Dictionary(uniqueKeysWithValues: preprocessed.lines.map { ($0.index, $0) })

        var highSensitiveRangesByLine: [Int: [Range<String.Index>]] = [:]
        for match in highSensitivityMatches where match.category.sensitivityLevel == .high {
            for span in match.spans {
                highSensitiveRangesByLine[span.lineIndex, default: []].append(span.range)
            }
        }

        var fastMatchedRangesByLine: [Int: [Range<String.Index>]] = [:]
        for match in fastRuleMatches {
            for span in match.spans {
                fastMatchedRangesByLine[span.lineIndex, default: []].append(span.range)
            }
        }

        let effectiveCrop = cropRect.isEmpty ? PixelRect(CGRect(origin: .zero, size: imageSize)) : cropRect
        let medianLineHeight = computeMedianLineHeight(ocrLines)

        // 为全部视觉目标分配稳定的 F1..Fm / B1..Bj 编号。
        let orderedVisuals = assignVisualAnchors(visualDetections)

        if ocrLines.isEmpty {
            // 纯图片（无文字但可能有人脸/二维码）：保留视觉锚点到主区域。
            var candidates: [CandidateNodeID: RedactionCandidateNode] = [:]
            var standaloneIDs: [CandidateNodeID] = []
            for visual in orderedVisuals {
                let roleDesc = visual.detection.category == .face ? "face_photo" : "barcode"
                let node = RedactionCandidateNode(
                    id: visual.id,
                    kind: visual.kind,
                    surfaceText: roleDesc,
                    regionRole: .main,
                    structuralContext: .visual(roleDescription: roleDesc, nearbyText: nil),
                    lineIndex: nil,
                    textRange: nil,
                    resolvedRegions: [visual.detection.region],
                    referenceLineHeight: 0,
                    defaultFastEnabled: true
                )
                candidates[visual.id] = node
                standaloneIDs.append(visual.id)
            }
            let region = ScreenRegion(
                id: "@R1",
                role: .main,
                bounds: effectiveCrop,
                blocks: [],
                standaloneVisualIDs: standaloneIDs
            )
            return ScreenSceneGraph(
                imageSize: imageSize,
                cropRect: effectiveCrop,
                regions: standaloneIDs.isEmpty ? [] : [region],
                maskedLines: preprocessed.lines,
                candidateSpansByLine: [:],
                candidatesByID: candidates,
                tableColumnsByID: [:]
            )
        }

        // 超密文本（> 400 行）走快速线性降级路径，无需借用 NLTokenizer，稳定守住 < 15ms 性能预算。
        if ocrLines.count > denseTextFastPathThreshold {
            var denseBuilder = GraphBuilder(
                maskedByIndex: maskedByIndex,
                highSensitiveRangesByLine: highSensitiveRangesByLine,
                fastMatchedRangesByLine: fastMatchedRangesByLine,
                hasCustomDirective: hasCustomDirective,
                tokenizer: nil,
                estimatedLineCount: min(ocrLines.count, 340)
            )
            return buildFastLinearGraph(
                ocrLines: ocrLines,
                orderedVisuals: orderedVisuals,
                preprocessedLines: preprocessed.lines,
                imageSize: imageSize,
                cropRect: effectiveCrop,
                builder: &denseBuilder
            )
        }

        return CandidateSpanTokenizer.withPooledTokenizer { pooledTokenizer in
            var builder = GraphBuilder(
                maskedByIndex: maskedByIndex,
                highSensitiveRangesByLine: highSensitiveRangesByLine,
                fastMatchedRangesByLine: fastMatchedRangesByLine,
                hasCustomDirective: hasCustomDirective,
                tokenizer: pooledTokenizer,
                estimatedLineCount: ocrLines.count
            )

            // 1. 递归 X-Y 投影切分宏观功能区域（header / sidebar / main / footer）。
            let rawRegions = segmentRegions(
                lines: ocrLines,
                visuals: orderedVisuals,
                cropRect: effectiveCrop,
                medianLineHeight: medianLineHeight
            )

            // 2. 在各 Region 内部独立排序、检测块结构与绑定视觉锚点。
            var finalRegions: [ScreenRegion] = []
            finalRegions.reserveCapacity(rawRegions.count)
            var consumedVisualIDs: Set<CandidateNodeID> = []

            for (regionIdx, rawRegion) in rawRegions.enumerated() {
                let regionID = "@R\(regionIdx + 1)"
                let regionVisuals = orderedVisuals.filter { visual in
                    !consumedVisualIDs.contains(visual.id) && isVisual(visual.detection.region, inRegion: rawRegion.bounds, cropRect: effectiveCrop, regionCount: rawRegions.count)
                }
                let builtRegion = analyzeRegion(
                    regionID: regionID,
                    role: rawRegion.role,
                    bounds: rawRegion.bounds,
                    lines: rawRegion.lines,
                    visuals: regionVisuals,
                    medianLineHeight: medianLineHeight,
                    builder: &builder
                )
                for v in regionVisuals {
                    consumedVisualIDs.insert(v.id)
                }
                finalRegions.append(builtRegion)
            }

            // 任何未被区域归属的剩余视觉目标归入最后一个主区域。
            let remainingVisuals = orderedVisuals.filter { !consumedVisualIDs.contains($0.id) }
            if !remainingVisuals.isEmpty {
                let targetIdx = finalRegions.firstIndex(where: { $0.role == .main }) ?? max(0, finalRegions.count - 1)
                if finalRegions.indices.contains(targetIdx) {
                    var extraIDs = finalRegions[targetIdx].standaloneVisualIDs
                    for visual in remainingVisuals {
                        let nearby = findNearbyText(
                            for: visual.detection.region,
                            in: ocrLines,
                            maskedByIndex: maskedByIndex,
                            medianLineHeight: medianLineHeight
                        )
                        let roleDesc = visual.detection.category == .face ? "face_photo" : "barcode"
                        builder.candidatesByID[visual.id] = RedactionCandidateNode(
                            id: visual.id,
                            kind: visual.kind,
                            surfaceText: roleDesc,
                            regionRole: finalRegions[targetIdx].role,
                            structuralContext: .visual(roleDescription: roleDesc, nearbyText: nearby),
                            lineIndex: nil,
                            textRange: nil,
                            resolvedRegions: [visual.detection.region],
                            referenceLineHeight: 0,
                            defaultFastEnabled: true
                        )
                        extraIDs.append(visual.id)
                    }
                    let old = finalRegions[targetIdx]
                    finalRegions[targetIdx] = ScreenRegion(
                        id: old.id,
                        role: old.role,
                        bounds: old.bounds,
                        blocks: old.blocks,
                        standaloneVisualIDs: extraIDs
                    )
                }
            }

            return ScreenSceneGraph(
                imageSize: imageSize,
                cropRect: effectiveCrop,
                regions: finalRegions,
                maskedLines: preprocessed.lines,
                candidateSpansByLine: builder.candidateSpansByLine,
                candidatesByID: builder.candidatesByID,
                tableColumnsByID: builder.tableColumnsByID
            )
        }
    }

    // MARK: - 内部数据结构与构建器

    private struct VisualAnchor {
        let id: CandidateNodeID
        let kind: CandidateKind
        let detection: VisualDetection
    }

    private struct RawRegion {
        let role: RegionRole
        let bounds: PixelRect
        let lines: [OCRLine]
    }

    private struct VisualRow {
        let lines: [OCRLine]
        let bounds: CGRect
        let avgHeight: CGFloat
    }

    private struct GraphBuilder {
        let maskedByIndex: [Int: NumberedLine]
        let highSensitiveRangesByLine: [Int: [Range<String.Index>]]
        let fastMatchedRangesByLine: [Int: [Range<String.Index>]]
        let hasCustomDirective: Bool
        let tokenizer: NLTokenizer?

        var nextTextNodeIndex = 0
        var nextTableIndex = 1
        var candidateSpansByLine: [Int: [CandidateNodeID]]
        var candidatesByID: [CandidateNodeID: RedactionCandidateNode]
        var tableColumnsByID: [CandidateNodeID: TableColumnDescriptor] = [:]

        init(
            maskedByIndex: [Int: NumberedLine],
            highSensitiveRangesByLine: [Int: [Range<String.Index>]],
            fastMatchedRangesByLine: [Int: [Range<String.Index>]],
            hasCustomDirective: Bool,
            tokenizer: NLTokenizer?,
            estimatedLineCount: Int
        ) {
            self.maskedByIndex = maskedByIndex
            self.highSensitiveRangesByLine = highSensitiveRangesByLine
            self.fastMatchedRangesByLine = fastMatchedRangesByLine
            self.hasCustomDirective = hasCustomDirective
            self.tokenizer = tokenizer
            candidateSpansByLine = Dictionary(minimumCapacity: estimatedLineCount)
            candidatesByID = Dictionary(minimumCapacity: estimatedLineCount)
        }

        mutating func allocateTextNodes(
            for line: OCRLine,
            regionRole: RegionRole,
            structuralContext: NodeStructuralContext,
            restrictionRange: Range<String.Index>? = nil
        ) -> [CandidateNodeID] {
            let spans = CandidateSpanTokenizer.tokenize(
                line: line,
                restrictionRange: restrictionRange,
                maskedOutRanges: highSensitiveRangesByLine[line.index] ?? [],
                fastMatchedRanges: fastMatchedRangesByLine[line.index] ?? [],
                structuralContext: structuralContext,
                hasCustomDirective: hasCustomDirective,
                sharedTokenizer: tokenizer
            )

            var ids: [CandidateNodeID] = []
            ids.reserveCapacity(spans.count)
            for span in spans {
                let id = CandidateNodeID("N\(nextTextNodeIndex)")
                nextTextNodeIndex += 1
                let node = RedactionCandidateNode(
                    id: id,
                    kind: .textSpan,
                    surfaceText: span.surfaceText,
                    regionRole: regionRole,
                    structuralContext: structuralContext,
                    lineIndex: line.index,
                    textRange: span.range,
                    resolvedRegions: span.resolvedRegions,
                    referenceLineHeight: line.bounds.rect.height,
                    defaultFastEnabled: span.defaultFastEnabled
                )
                candidatesByID[id] = node
                ids.append(id)
            }

            if !ids.isEmpty {
                candidateSpansByLine[line.index, default: []].append(contentsOf: ids)
            }
            return ids
        }
    }

    // MARK: - 视觉锚点编号

    private static func assignVisualAnchors(_ detections: [VisualDetection]) -> [VisualAnchor] {
        let sorted = detections.sorted { lhs, rhs in
            if abs(lhs.region.rect.minY - rhs.region.rect.minY) > 6 {
                return lhs.region.rect.minY < rhs.region.rect.minY
            }
            return lhs.region.rect.minX < rhs.region.rect.minX
        }

        var faceCounter = 1
        var barcodeCounter = 1
        var anchors: [VisualAnchor] = []
        anchors.reserveCapacity(sorted.count)

        for detection in sorted {
            switch detection.category {
            case .face:
                anchors.append(VisualAnchor(id: CandidateNodeID("F\(faceCounter)"), kind: .faceAnchor, detection: detection))
                faceCounter += 1
            case .barcode:
                anchors.append(VisualAnchor(id: CandidateNodeID("B\(barcodeCounter)"), kind: .barcodeAnchor, detection: detection))
                barcodeCounter += 1
            default:
                continue
            }
        }
        return anchors
    }

    // MARK: - 步骤 1：递归 X-Y 空白走廊切分（header / sidebar / main / footer）

    private static func segmentRegions(
        lines: [OCRLine],
        visuals: [VisualAnchor],
        cropRect: PixelRect,
        medianLineHeight: CGFloat
    ) -> [RawRegion] {
        let crop = cropRect.rect
        guard crop.width > 0, crop.height > 0, lines.count >= 2 else {
            return [RawRegion(role: .main, bounds: cropRect, lines: lines)]
        }

        var remaining = lines
        var regions: [RawRegion] = []

        // 1a. 剥离顶栏 header（y <= 0.18 H 且与下方存在 >= 1.2 * H_med 空白带）。
        let headerCutoff = crop.minY + crop.height * 0.18
        let sortedByTop = remaining.sorted { $0.bounds.rect.minY < $1.bounds.rect.minY }
        let topCandidates = sortedByTop.filter { $0.bounds.rect.maxY <= headerCutoff }
        let belowTop = sortedByTop.filter { $0.bounds.rect.maxY > headerCutoff }
        if !topCandidates.isEmpty, !belowTop.isEmpty {
            let maxTopY = topCandidates.map(\.bounds.rect.maxY).max() ?? 0
            let minBelowY = belowTop.map(\.bounds.rect.minY).min() ?? 0
            if minBelowY - maxTopY >= medianLineHeight * 1.2 {
                let headerRect = CGRect(x: crop.minX, y: crop.minY, width: crop.width, height: max(1, (maxTopY + minBelowY) * 0.5 - crop.minY))
                regions.append(RawRegion(role: .header, bounds: PixelRect(headerRect), lines: topCandidates))
                remaining = belowTop
            }
        }

        // 1b. 剥离底栏 footer（y >= 0.84 H 且与上方存在 >= 1.2 * H_med 空白带）。
        var footerRegion: RawRegion?
        let footerCutoff = crop.minY + crop.height * 0.84
        let aboveFooter = remaining.filter { $0.bounds.rect.minY < footerCutoff }
        let footerCandidates = remaining.filter { $0.bounds.rect.minY >= footerCutoff }
        if !aboveFooter.isEmpty, !footerCandidates.isEmpty {
            let maxAboveY = aboveFooter.map(\.bounds.rect.maxY).max() ?? 0
            let minFooterY = footerCandidates.map(\.bounds.rect.minY).min() ?? 0
            if minFooterY - maxAboveY >= medianLineHeight * 1.2 {
                let splitY = (maxAboveY + minFooterY) * 0.5
                let footerRect = CGRect(x: crop.minX, y: splitY, width: crop.width, height: max(1, crop.maxY - splitY))
                footerRegion = RawRegion(role: .footer, bounds: PixelRect(footerRect), lines: footerCandidates)
                remaining = aboveFooter
            }
        }

        let middleTopY = regions.last?.bounds.rect.maxY ?? crop.minY
        let middleBottomY = footerRegion?.bounds.rect.minY ?? crop.maxY
        let middleBounds = CGRect(x: crop.minX, y: middleTopY, width: crop.width, height: max(1, middleBottomY - middleTopY))

        // 1c. 中部区域 X 轴垂直空白走廊检测（识别 sidebar + main 或双栏等宽 main）。
        if let verticalSplit = detectVerticalColumnSplit(
            lines: remaining,
            visuals: visuals,
            bounds: middleBounds,
            medianLineHeight: medianLineHeight
        ) {
            regions.append(contentsOf: verticalSplit)
        } else if !remaining.isEmpty {
            regions.append(RawRegion(role: .main, bounds: PixelRect(middleBounds), lines: remaining))
        }

        if let footerRegion {
            regions.append(footerRegion)
        }

        return regions.isEmpty ? [RawRegion(role: .main, bounds: cropRect, lines: lines)] : regions
    }

    private static func detectVerticalColumnSplit(
        lines: [OCRLine],
        visuals: [VisualAnchor],
        bounds: CGRect,
        medianLineHeight: CGFloat
    ) -> [RawRegion]? {
        guard lines.count >= 4, bounds.width > 0 else { return nil }

        // 若存在居中系统消息或左右边缘聊天头像，则属于对话界面而非多栏布局。
        let hasChatAvatar = visuals.contains { v in
            guard v.detection.category == .face else { return false }
            let r = v.detection.region.rect
            let aspect = r.width / max(1, r.height)
            let isSquareish = aspect >= 0.65 && aspect <= 1.5 && r.width <= bounds.width * 0.16
            let nearLeft = (r.minX - bounds.minX) <= bounds.width * 0.16
            let nearRight = (bounds.maxX - r.maxX) <= bounds.width * 0.16
            return isSquareish && (nearLeft || nearRight)
        }
        if hasChatAvatar { return nil }

        // 忽略横跨超过 75% 区域宽度的通栏标题。
        let narrowLines = lines.filter { $0.bounds.rect.width <= bounds.width * 0.75 }
        guard narrowLines.count >= 4 else { return nil }

        // 构建 128 格 X 轴投影直方图（O(N) 极速）。
        let binCount = 128
        var occupied = [Int](repeating: 0, count: binCount)
        let invW = CGFloat(binCount) / bounds.width

        for line in narrowLines {
            let startBin = max(0, min(binCount - 1, Int(((line.bounds.rect.minX - bounds.minX) * invW).rounded(.down))))
            let endBin = max(0, min(binCount - 1, Int(((line.bounds.rect.maxX - bounds.minX) * invW).rounded(.up))))
            if startBin <= endBin {
                for b in startBin ... endBin {
                    occupied[b] += 1
                }
            }
        }

        // 查找最宽的内部垂直空白走廊（位于 [12%, 82%] 区间内，且宽度 >= 2.0 * H_med）。
        let minBin = Int(Double(binCount) * 0.10)
        let maxBin = Int(Double(binCount) * 0.85)
        let binWidth = bounds.width / CGFloat(binCount)
        let minCorridorBins = max(2, Int(ceil((medianLineHeight * 2.0) / binWidth)))

        var bestStart = -1
        var bestLen = 0
        var curStart = -1
        var curLen = 0

        for b in minBin ..< maxBin {
            if occupied[b] == 0 {
                if curStart == -1 { curStart = b }
                curLen += 1
                if curLen > bestLen {
                    bestLen = curLen
                    bestStart = curStart
                }
            } else {
                curStart = -1
                curLen = 0
            }
        }

        guard bestStart >= 0, bestLen >= minCorridorBins else { return nil }

        let splitX = bounds.minX + (CGFloat(bestStart) + CGFloat(bestLen) * 0.5) * binWidth
        let leftLines = lines.filter { $0.bounds.rect.midX < splitX }
        let rightLines = lines.filter { $0.bounds.rect.midX >= splitX }
        guard leftLines.count >= 2, rightLines.count >= 2 else { return nil }

        // 校验左右两栏在 Y 轴上确实存在显著垂直重叠（避免把上下错落的左右聊天气泡误切为双栏）。
        let leftMinY = leftLines.map(\.bounds.rect.minY).min() ?? 0
        let leftMaxY = leftLines.map(\.bounds.rect.maxY).max() ?? 0
        let rightMinY = rightLines.map(\.bounds.rect.minY).min() ?? 0
        let rightMaxY = rightLines.map(\.bounds.rect.maxY).max() ?? 0
        let overlapY = min(leftMaxY, rightMaxY) - max(leftMinY, rightMinY)
        let minSpanY = max(1, min(leftMaxY - leftMinY, rightMaxY - rightMinY))
        guard overlapY / minSpanY >= 0.45 else { return nil }

        // 防止将「双列键值表单」或「多列二维表格」误切为 sidebar + main：
        // 先用 O(N) 廉价条件快速短路，仅在必要时执行双指针 O(L+R) 行对齐校验。
        let corridorWidth = CGFloat(bestLen) * binWidth
        if corridorWidth <= bounds.width * 0.35,
           !lines.contains(where: { looksLikeTerminalOrCode($0.text) }),
           lines.allSatisfy({ $0.text.trimmingCharacters(in: .whitespaces).count <= 24 })
        {
            let leftRows = clusterIntoVisualRows(leftLines)
            let rightRows = clusterIntoVisualRows(rightLines)
            if abs(leftRows.count - rightRows.count) <= 1 {
                var alignedPairs = 0
                var rPtr = 0
                for lRow in leftRows {
                    while rPtr < rightRows.count,
                          rightRows[rPtr].bounds.midY < lRow.bounds.midY - max(rightRows[rPtr].avgHeight, lRow.avgHeight) * 0.5
                    {
                        rPtr += 1
                    }
                    if rPtr < rightRows.count,
                       abs(rightRows[rPtr].bounds.midY - lRow.bounds.midY) <= max(rightRows[rPtr].avgHeight, lRow.avgHeight) * 0.5
                    {
                        alignedPairs += 1
                        rPtr += 1
                    }
                }
                let maxRowCount = max(1, max(leftRows.count, rightRows.count))
                if Double(alignedPairs) / Double(maxRowCount) >= 0.72 {
                    return nil
                }
            }
        }

        let leftFraction = (splitX - bounds.minX) / bounds.width
        let leftRole: RegionRole = (leftFraction >= 0.12 && leftFraction <= 0.36) ? .sidebar : .main
        let leftRect = CGRect(x: bounds.minX, y: bounds.minY, width: splitX - bounds.minX, height: bounds.height)
        let rightRect = CGRect(x: splitX, y: bounds.minY, width: bounds.maxX - splitX, height: bounds.height)

        return [
            RawRegion(role: leftRole, bounds: PixelRect(leftRect), lines: leftLines),
            RawRegion(role: .main, bounds: PixelRect(rightRect), lines: rightLines),
        ]
    }

    // MARK: - 步骤 2–6：单 Region 内部结构块解析与视觉锚点绑定

    private static func analyzeRegion(
        regionID: String,
        role: RegionRole,
        bounds: PixelRect,
        lines: [OCRLine],
        visuals: [VisualAnchor],
        medianLineHeight: CGFloat,
        builder: inout GraphBuilder
    ) -> ScreenRegion {
        let rows = clusterIntoVisualRows(lines)
        let regionRect = bounds.rect

        // 分类本区域内的头像候选（左/右边缘正方形人脸）与独立视觉锚点。
        var leftAvatars: [VisualAnchor] = []
        var rightAvatars: [VisualAnchor] = []
        var standaloneVisuals: [VisualAnchor] = []

        for visual in visuals {
            if visual.detection.category == .face {
                let r = visual.detection.region.rect
                let aspect = r.width / max(1, r.height)
                let isSquareish = aspect >= 0.65 && aspect <= 1.5 && r.width <= regionRect.width * 0.18
                if isSquareish, (r.minX - regionRect.minX) <= regionRect.width * 0.16 {
                    leftAvatars.append(visual)
                    continue
                }
                if isSquareish, (regionRect.maxX - r.maxX) <= regionRect.width * 0.16 {
                    rightAvatars.append(visual)
                    continue
                }
            }
            standaloneVisuals.append(visual)
        }

        // 预判定该区域是否呈现即时通讯聊天布局特征。
        let regionLooksLikeChat = isChatRegion(
            rows: rows,
            regionRect: regionRect,
            hasSideAvatars: !leftAvatars.isEmpty || !rightAvatars.isEmpty
        )

        var blocks: [LayoutBlock] = []
        var boundAvatarIDs: Set<CandidateNodeID> = []
        var rowIndex = 0

        while rowIndex < rows.count {
            // 优先检测二维表格（连续 >= 3 行对齐 >= 2 条列轨道）。
            if let tableMatch = tryDetectTable(
                startingAt: rowIndex,
                in: rows,
                regionRole: role,
                medianLineHeight: medianLineHeight,
                builder: &builder
            ) {
                blocks.append(.table(tableMatch.table))
                rowIndex = tableMatch.nextRowIndex
                continue
            }

            // 其次检测连续键值表单（内联 `Key: Value` 或跨框 `Key   Value`）。
            if let kvMatch = tryDetectKeyValueRows(
                startingAt: rowIndex,
                in: rows,
                regionRect: regionRect,
                regionRole: role,
                medianLineHeight: medianLineHeight,
                builder: &builder
            ) {
                blocks.append(.keyValueRows(kvMatch.rows))
                rowIndex = kvMatch.nextRowIndex
                continue
            }

            // 其次检测聊天气泡（当区域具备对话特征时）。
            if regionLooksLikeChat,
               let chatMatch = tryDetectChatBubble(
                   startingAt: rowIndex,
                   in: rows,
                   regionRect: regionRect,
                   regionRole: role,
                   medianLineHeight: medianLineHeight,
                   leftAvatars: leftAvatars,
                   rightAvatars: rightAvatars,
                   boundAvatarIDs: &boundAvatarIDs,
                   builder: &builder
               )
            {
                blocks.append(.chatBubble(chatMatch.bubble))
                rowIndex = chatMatch.nextRowIndex
                continue
            }

            // 其次检测终端 / 代码块。
            if rows[rowIndex].lines.count == 1, looksLikeTerminalOrCode(rows[rowIndex].lines[0].text) {
                var termLines: [Int] = []
                while rowIndex < rows.count,
                      rows[rowIndex].lines.count == 1,
                      looksLikeTerminalOrCode(rows[rowIndex].lines[0].text)
                {
                    let line = rows[rowIndex].lines[0]
                    _ = builder.allocateTextNodes(for: line, regionRole: role, structuralContext: .terminalOrCode)
                    termLines.append(line.index)
                    rowIndex += 1
                }
                blocks.append(.terminal(lineIndices: termLines))
                continue
            }

            // 兜底为常规段落（按字号分层）。
            let row = rows[rowIndex]
            let tier = classifyTypographyTier(row: row, medianLineHeight: medianLineHeight)
            var paragraphLineIndices: [Int] = []
            for line in row.lines {
                _ = builder.allocateTextNodes(for: line, regionRole: role, structuralContext: .plain(tier: tier))
                paragraphLineIndices.append(line.index)
            }
            blocks.append(.paragraph(lineIndices: paragraphLineIndices, tier: tier))
            rowIndex += 1
        }

        // 未被聊天气泡绑定的头像退化为独立视觉节点。
        let unboundAvatars = (leftAvatars + rightAvatars).filter { !boundAvatarIDs.contains($0.id) }
        var standaloneIDs: [CandidateNodeID] = []
        for visual in standaloneVisuals + unboundAvatars {
            let nearby = findNearbyText(
                for: visual.detection.region,
                in: lines,
                maskedByIndex: builder.maskedByIndex,
                medianLineHeight: medianLineHeight
            )
            let roleDesc = visual.detection.category == .face ? "face_photo" : "barcode"
            builder.candidatesByID[visual.id] = RedactionCandidateNode(
                id: visual.id,
                kind: visual.kind,
                surfaceText: roleDesc,
                regionRole: role,
                structuralContext: .visual(roleDescription: roleDesc, nearbyText: nearby),
                lineIndex: nil,
                textRange: nil,
                resolvedRegions: [visual.detection.region],
                referenceLineHeight: 0,
                defaultFastEnabled: true
            )
            standaloneIDs.append(visual.id)
        }

        return ScreenRegion(
            id: regionID,
            role: role,
            bounds: bounds,
            blocks: blocks,
            standaloneVisualIDs: standaloneIDs
        )
    }

    // MARK: - 视觉行聚类与字号分层

    private static func clusterIntoVisualRows(_ lines: [OCRLine]) -> [VisualRow] {
        guard !lines.isEmpty else { return [] }
        let sortedByY = lines.sorted { lhs, rhs in
            if abs(lhs.bounds.rect.midY - rhs.bounds.rect.midY) > 0.5 {
                return lhs.bounds.rect.midY < rhs.bounds.rect.midY
            }
            return lhs.bounds.rect.minX < rhs.bounds.rect.minX
        }

        var rawGroups: [(lines: [OCRLine], avgMidY: CGFloat, avgHeight: CGFloat)] = []
        for line in sortedByY {
            let r = line.bounds.rect
            if var last = rawGroups.last {
                let tolerance = max(last.avgHeight, r.height) * 0.45
                if abs(r.midY - last.avgMidY) <= tolerance {
                    let count = CGFloat(last.lines.count)
                    last.lines.append(line)
                    last.avgMidY = (last.avgMidY * count + r.midY) / (count + 1)
                    last.avgHeight = (last.avgHeight * count + r.height) / (count + 1)
                    rawGroups[rawGroups.count - 1] = last
                    continue
                }
            }
            rawGroups.append((lines: [line], avgMidY: r.midY, avgHeight: r.height))
        }

        rawGroups.sort { $0.avgMidY < $1.avgMidY }

        return rawGroups.map { group in
            let ordered = group.lines.sorted { $0.bounds.rect.minX < $1.bounds.rect.minX }
            let union = ordered.dropFirst().reduce(ordered[0].bounds.rect) { $0.union($1.bounds.rect) }
            return VisualRow(lines: ordered, bounds: union, avgHeight: group.avgHeight)
        }
    }

    private static func classifyTypographyTier(row: VisualRow, medianLineHeight: CGFloat) -> TypographyTier {
        if row.lines.contains(where: \.isTitle) || row.avgHeight >= medianLineHeight * 1.30 {
            return .title
        }
        if row.avgHeight <= medianLineHeight * 0.82 {
            return .meta
        }
        return .body
    }

    // MARK: - 二维表格检测（TableBlock）

    private struct ColumnTrack {
        var minX: CGFloat
        var maxX: CGFloat
        var centerX: CGFloat { (minX + maxX) * 0.5 }
    }

    private static func tryDetectTable(
        startingAt startIndex: Int,
        in rows: [VisualRow],
        regionRole: RegionRole,
        medianLineHeight: CGFloat,
        builder: inout GraphBuilder
    ) -> (table: TableBlock, nextRowIndex: Int)? {
        guard startIndex + 2 < rows.count, rows[startIndex].lines.count >= 2 else {
            return nil
        }

        // 收集连续多列视觉行（允许间隔 <= 3.0 * H_med）。
        var endIndex = startIndex
        while endIndex < rows.count {
            let row = rows[endIndex]
            guard row.lines.count >= 2 else { break }
            if endIndex > startIndex {
                let gap = row.bounds.minY - rows[endIndex - 1].bounds.maxY
                if gap > medianLineHeight * 3.0 { break }
            }
            endIndex += 1
        }

        let rowSlice = Array(rows[startIndex ..< endIndex])
        guard rowSlice.count >= 3 else { return nil }

        // 若全为 2 段，仅当首行具备明确表头视觉特征（isTitle 或字号更大）时才按 2 列表格处理，
        // 否则（无表头视觉区分且左列为表单字段名）交由键值表单 KV 识别器处理。
        let allTwoSegments = rowSlice.allSatisfy { $0.lines.count == 2 }
        if allTwoSegments {
            let leftHasColon = rowSlice.contains {
                let t = $0.lines[0].text.trimmingCharacters(in: .whitespaces)
                return t.hasSuffix(":") || t.hasSuffix("：")
            }
            let firstRowRightLooksLikeValue = looksLikeConcreteFieldValue(rowSlice[0].lines[1].text)
            let bodyAvgH = rowSlice.dropFirst().map(\.avgHeight).reduce(0, +) / CGFloat(max(1, rowSlice.count - 1))
            let firstRowHasVisualHeaderCue = rowSlice[0].lines.contains(where: \.isTitle)
                || rowSlice[0].avgHeight >= bodyAvgH * 1.12
            if leftHasColon || firstRowRightLooksLikeValue || !firstRowHasVisualHeaderCue {
                return nil
            }
        }

        // 聚类列轨道（ColumnTrack）。
        var tracks: [ColumnTrack] = []
        let allCellsSorted = rowSlice.flatMap(\.lines).sorted { $0.bounds.rect.minX < $1.bounds.rect.minX }
        let trackTolerance = max(6, medianLineHeight * 0.5)

        for cell in allCellsSorted {
            let r = cell.bounds.rect
            if let matchIdx = tracks.firstIndex(where: { track in
                r.minX <= track.maxX + trackTolerance && r.maxX >= track.minX - trackTolerance
            }) {
                tracks[matchIdx].minX = min(tracks[matchIdx].minX, r.minX)
                tracks[matchIdx].maxX = max(tracks[matchIdx].maxX, r.maxX)
            } else {
                tracks.append(ColumnTrack(minX: r.minX, maxX: r.maxX))
            }
        }
        tracks.sort { $0.minX < $1.minX }
        guard tracks.count >= 2 else { return nil }

        // 将每行单元格分配至列轨道，计算填充率与无冲突比例。
        var grid: [[OCRLine?]] = Array(repeating: Array(repeating: nil, count: tracks.count), count: rowSlice.count)
        var totalCells = 0
        var assignedWithoutConflict = 0

        for (rIdx, row) in rowSlice.enumerated() {
            for cell in row.lines {
                totalCells += 1
                let bestCol = tracks.indices.min { lhs, rhs in
                    abs(cell.bounds.rect.midX - tracks[lhs].centerX) < abs(cell.bounds.rect.midX - tracks[rhs].centerX)
                }
                if let col = bestCol, grid[rIdx][col] == nil {
                    grid[rIdx][col] = cell
                    assignedWithoutConflict += 1
                }
            }
        }

        let fillRatio = Double(assignedWithoutConflict) / Double(rowSlice.count * tracks.count)
        let nonConflictRatio = Double(assignedWithoutConflict) / Double(max(1, totalCells))
        guard fillRatio >= 0.50, nonConflictRatio >= 0.75 else { return nil }

        // 判定首行是否为表头行（headerRow）：表头绝不生成数据行候选节点！
        let firstRowCells = grid[0].compactMap { $0 }
        let bodyAvgHeight = rowSlice.dropFirst().map(\.avgHeight).reduce(0, +) / CGFloat(max(1, rowSlice.count - 1))
        let hasHeaderRow = isLikelyTableHeader(firstRowCells: firstRowCells, firstRowHeight: rowSlice[0].avgHeight, bodyAvgHeight: bodyAvgHeight)

        let tableID = "@T\(builder.nextTableIndex)"
        builder.nextTableIndex += 1

        let headers: [String] = (0 ..< tracks.count).map { col in
            if hasHeaderRow, let headerCell = grid[0][col] {
                let cleaned = headerCell.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? "C\(col + 1)" : cleaned
            }
            return "C\(col + 1)"
        }

        let dataStartRow = hasHeaderRow ? 1 : 0
        let dataRowCount = rowSlice.count - dataStartRow
        guard dataRowCount >= 1 else { return nil }

        var columnCellIDs: [[CandidateNodeID]] = Array(repeating: [], count: tracks.count)
        for dataOffset in 0 ..< dataRowCount {
            let gridRow = dataStartRow + dataOffset
            let logicalRowIndex = dataOffset + 1 // 1-based 数据行号
            for col in 0 ..< tracks.count {
                guard let cellLine = grid[gridRow][col] else { continue }
                let ids = builder.allocateTextNodes(
                    for: cellLine,
                    regionRole: regionRole,
                    structuralContext: .tableCell(
                        tableID: tableID,
                        columnIndex: col + 1,
                        columnHeader: headers[col],
                        rowIndex: logicalRowIndex
                    )
                )
                columnCellIDs[col].append(contentsOf: ids)
            }
        }

        var descriptors: [TableColumnDescriptor] = []
        for col in 0 ..< tracks.count {
            let colID = CandidateNodeID("\(tableID).C\(col + 1)")
            let descriptor = TableColumnDescriptor(
                columnID: colID,
                columnIndex: col + 1,
                headerTitle: headers[col],
                cellNodeIDs: columnCellIDs[col]
            )
            descriptors.append(descriptor)
            builder.tableColumnsByID[colID] = descriptor
        }

        let unionRect = rowSlice.dropFirst().reduce(rowSlice[0].bounds) { $0.union($1.bounds) }
        let tableBlock = TableBlock(
            tableID: tableID,
            columns: descriptors,
            rowCount: dataRowCount,
            bounds: PixelRect(unionRect)
        )
        return (tableBlock, endIndex)
    }

    private static func isLikelyTableHeader(
        firstRowCells: [OCRLine],
        firstRowHeight: CGFloat,
        bodyAvgHeight: CGFloat
    ) -> Bool {
        guard !firstRowCells.isEmpty else { return false }
        if firstRowCells.contains(where: \.isTitle) { return true }
        if firstRowHeight >= bodyAvgHeight * 1.12 { return true }
        // 所有首行单元格均为简短非数值/非金额/非日期短语时，判定为表头行。
        return firstRowCells.allSatisfy { cell in
            let text = cell.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 16 else { return false }
            return !looksLikeConcreteFieldValue(text)
        }
    }

    private static func looksLikeConcreteFieldValue(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("¥") || trimmed.contains("￥") || trimmed.contains("$") || trimmed.contains("@") {
            return true
        }
        // 包含连续 3 位以上数字（金额、日期、工号、手机号、卡号等）
        var consecutiveDigits = 0
        for ch in trimmed {
            if ch.isNumber {
                consecutiveDigits += 1
                if consecutiveDigits >= 3 { return true }
            } else {
                consecutiveDigits = 0
            }
        }
        return false
    }

    // MARK: - 键值表单检测（KeyValueRowBlock）

    private static func tryDetectKeyValueRows(
        startingAt startIndex: Int,
        in rows: [VisualRow],
        regionRect: CGRect,
        regionRole: RegionRole,
        medianLineHeight: CGFloat,
        builder: inout GraphBuilder
    ) -> (rows: [KeyValueRowBlock], nextRowIndex: Int)? {
        var collected: [KeyValueRowBlock] = []
        var idx = startIndex

        while idx < rows.count {
            let row = rows[idx]
            if idx > startIndex {
                let gap = row.bounds.minY - rows[idx - 1].bounds.maxY
                if gap > medianLineHeight * 2.8 { break }
            }

            // 形态 A：单框内联 `Key: Value` / `Key：Value` / `Key = Value`
            if row.lines.count == 1, let inlineKV = parseInlineKeyValue(line: row.lines[0]) {
                let nodeIDs = builder.allocateTextNodes(
                    for: row.lines[0],
                    regionRole: regionRole,
                    structuralContext: .keyValue(keyLabel: inlineKV.keyText),
                    restrictionRange: inlineKV.valueRange
                )
                collected.append(
                    KeyValueRowBlock(
                        keyText: inlineKV.keyText,
                        valueLineIndex: row.lines[0].index,
                        valueNodeIDs: nodeIDs,
                        bounds: row.lines[0].bounds
                    )
                )
                idx += 1
                continue
            }

            // 形态 B：双框跨框同行对齐 `Key    Value`
            if row.lines.count == 2,
               isCrossBoxKeyValueCandidate(
                   row: row,
                   allRows: rows,
                   rowIndex: idx,
                   regionWidth: regionRect.width,
                   medianLineHeight: medianLineHeight
               )
            {
                let keyLine = row.lines[0]
                let valueLine = row.lines[1]
                let keyText = keyLine.text
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t:："))
                let nodeIDs = builder.allocateTextNodes(
                    for: valueLine,
                    regionRole: regionRole,
                    structuralContext: .keyValue(keyLabel: keyText)
                )
                collected.append(
                    KeyValueRowBlock(
                        keyText: keyText,
                        valueLineIndex: valueLine.index,
                        valueNodeIDs: nodeIDs,
                        bounds: PixelRect(row.bounds)
                    )
                )
                idx += 1
                continue
            }

            break
        }

        guard !collected.isEmpty else { return nil }
        return (collected, idx)
    }

    private static func parseInlineKeyValue(
        line: OCRLine
    ) -> (keyText: String, valueRange: Range<String.Index>)? {
        let text = line.text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !looksLikeTerminalOrCode(trimmed) else { return nil }
        if trimmed.contains("http://") || trimmed.contains("https://") || trimmed.contains("file://") {
            return nil
        }

        // 查找首个分隔符 `：` / `:` / `=`
        guard let sepIndex = text.firstIndex(where: { $0 == "：" || $0 == ":" || $0 == "=" }) else {
            return nil
        }
        // 排除时间戳（如 `14:32`、`09:15:20`）
        if text[sepIndex] == ":",
           sepIndex > text.startIndex,
           text[text.index(before: sepIndex)].isNumber
        {
            let next = text.index(after: sepIndex)
            if next < text.endIndex, text[next].isNumber {
                return nil
            }
        }

        let rawKey = String(text[..<sepIndex]).trimmingCharacters(in: .whitespaces)
        guard !rawKey.isEmpty, rawKey.count <= 24 else { return nil }
        guard !rawKey.contains(where: { $0 == "。" || $0 == "！" || $0 == "？" || $0 == "，" || $0 == "," }) else {
            return nil
        }

        var valueStart = text.index(after: sepIndex)
        while valueStart < text.endIndex, text[valueStart].isWhitespace {
            valueStart = text.index(after: valueStart)
        }
        guard valueStart < text.endIndex else { return nil }

        return (rawKey, valueStart ..< text.endIndex)
    }

    private static func isCrossBoxKeyValueCandidate(
        row: VisualRow,
        allRows: [VisualRow],
        rowIndex: Int,
        regionWidth: CGFloat,
        medianLineHeight: CGFloat
    ) -> Bool {
        let left = row.lines[0]
        let right = row.lines[1]
        let gap = right.bounds.rect.minX - left.bounds.rect.maxX
        guard gap >= medianLineHeight * 0.4, gap <= regionWidth * 0.55 else {
            return false
        }

        let keyText = left.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyText.isEmpty, keyText.count <= 24 else { return false }
        let endsWithSentencePunct = keyText.hasSuffix("。") || keyText.hasSuffix("！") || keyText.hasSuffix("？") || keyText.hasSuffix(".")
        guard !endsWithSentencePunct else { return false }
        guard !looksLikeConcreteFieldValue(keyText) else { return false }

        // 若左段本身以冒号结尾，直接确认配对。
        if keyText.hasSuffix(":") || keyText.hasSuffix("：") {
            return true
        }

        // 否则检查上下相邻行是否存在另一条左边缘或右边缘对齐的 2 段行（构成表单列）。
        let alignTol = max(12, medianLineHeight * 1.2)
        let neighborIndices = [rowIndex - 1, rowIndex + 1].filter { allRows.indices.contains($0) }
        for nIdx in neighborIndices {
            let neighbor = allRows[nIdx]
            guard neighbor.lines.count == 2 else { continue }
            let nLeft = neighbor.lines[0].bounds.rect
            let leftAligned = abs(nLeft.minX - left.bounds.rect.minX) <= alignTol
            let rightAligned = abs(nLeft.maxX - left.bounds.rect.maxX) <= alignTol
            if leftAligned || rightAligned {
                return true
            }
        }
        return false
    }

    // MARK: - 聊天气泡角色推断与头像绑定（ChatBubbleBlock）

    private static func isChatRegion(
        rows: [VisualRow],
        regionRect: CGRect,
        hasSideAvatars: Bool
    ) -> Bool {
        if hasSideAvatars { return true }
        guard regionRect.width > 0 else { return false }
        var hasRight = false
        var hasLeft = false
        var hasCenterMeta = false
        for row in rows where row.lines.count == 1 {
            guard let role = classifyChatRowRole(row: row, regionRect: regionRect) else { continue }
            switch role {
            case .outgoingRight: hasRight = true
            case .incomingLeft: hasLeft = true
            case .systemCenter: hasCenterMeta = true
            }
        }
        return hasRight || (hasLeft && hasCenterMeta)
    }

    private static func classifyChatRowRole(row: VisualRow, regionRect: CGRect) -> ChatRole? {
        guard regionRect.width > 0 else { return nil }
        let w = regionRect.width
        let mL = max(0, row.bounds.minX - regionRect.minX)
        let mR = max(0, regionRect.maxX - row.bounds.maxX)

        if abs(mL - mR) <= 0.08 * w, row.bounds.width <= 0.55 * w {
            return .systemCenter
        }
        if mL < 0.25 * w, mR > mL + 0.10 * w {
            return .incomingLeft
        }
        if mR < 0.25 * w, mL > mR + 0.10 * w {
            return .outgoingRight
        }
        return nil
    }

    private static func tryDetectChatBubble(
        startingAt startIndex: Int,
        in rows: [VisualRow],
        regionRect: CGRect,
        regionRole: RegionRole,
        medianLineHeight: CGFloat,
        leftAvatars: [VisualAnchor],
        rightAvatars: [VisualAnchor],
        boundAvatarIDs: inout Set<CandidateNodeID>,
        builder: inout GraphBuilder
    ) -> (bubble: ChatBubbleBlock, nextRowIndex: Int)? {
        let firstRow = rows[startIndex]
        guard firstRow.lines.count == 1,
              let chatRole = classifyChatRowRole(row: firstRow, regionRect: regionRect)
        else {
            return nil
        }

        // 先匹配与首行对齐的头像锚点。
        let matchedAvatar: VisualAnchor? = {
            switch chatRole {
            case .incomingLeft:
                return findMatchingAvatar(
                    forTopRow: firstRow,
                    avatars: leftAvatars,
                    boundIDs: boundAvatarIDs,
                    isLeft: true,
                    medianLineHeight: medianLineHeight
                )
            case .outgoingRight:
                return findMatchingAvatar(
                    forTopRow: firstRow,
                    avatars: rightAvatars,
                    boundIDs: boundAvatarIDs,
                    isLeft: false,
                    medianLineHeight: medianLineHeight
                )
            case .systemCenter:
                return nil
            }
        }()

        // 合并属于同一聊天气泡的连续同行角色文本（遇到不同角色、过大间距或新头像时停止）。
        var bubbleRows: [VisualRow] = [firstRow]
        var idx = startIndex + 1

        if chatRole != .systemCenter {
            while idx < rows.count {
                let candidateRow = rows[idx]
                guard candidateRow.lines.count == 1,
                      classifyChatRowRole(row: candidateRow, regionRect: regionRect) == chatRole
                else {
                    break
                }
                let gap = candidateRow.bounds.minY - bubbleRows.last!.bounds.maxY
                guard gap <= medianLineHeight * 1.6 else { break }

                // 若下一行开始对齐到另一个尚未绑定的头像，说明是新的一条发言气泡。
                let nextAvatars = (chatRole == .incomingLeft) ? leftAvatars : rightAvatars
                let tempBound = matchedAvatar.map { boundAvatarIDs.union([$0.id]) } ?? boundAvatarIDs
                if findMatchingAvatar(
                    forTopRow: candidateRow,
                    avatars: nextAvatars,
                    boundIDs: tempBound,
                    isLeft: chatRole == .incomingLeft,
                    medianLineHeight: medianLineHeight
                ) != nil {
                    break
                }

                bubbleRows.append(candidateRow)
                idx += 1
            }
        }

        let bubbleBounds = bubbleRows.dropFirst().reduce(bubbleRows[0].bounds) { $0.union($1.bounds) }
        let avatarID = matchedAvatar?.id

        // 群聊发言人昵称识别：多行气泡首行字号更小（meta）或短单行昵称且不带句末标点。
        var senderNodeID: CandidateNodeID?
        var bodyLineIndices: [Int] = []
        var startBodyOffset = 0

        if chatRole != .systemCenter, bubbleRows.count >= 2 {
            let firstLine = bubbleRows[0].lines[0]
            let firstText = firstLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSmaller = bubbleRows[0].avgHeight <= bubbleRows[1].avgHeight * 0.92
            let isShortSenderCandidate = firstText.count <= 20
                && !firstText.contains("，")
                && !firstText.contains("。")
                && !firstText.contains("？")
                && !firstText.contains("！")
            let alignedWithAvatarTop = matchedAvatar.map { abs(firstLine.bounds.rect.minY - $0.detection.region.rect.minY) <= medianLineHeight * 1.1 } ?? false

            if isSmaller || (alignedWithAvatarTop && isShortSenderCandidate) {
                let senderIDs = builder.allocateTextNodes(
                    for: firstLine,
                    regionRole: regionRole,
                    structuralContext: .chat(role: chatRole, isSenderName: true, boundFaceID: avatarID)
                )
                senderNodeID = senderIDs.first
                startBodyOffset = 1
            }
        }

        for rOffset in startBodyOffset ..< bubbleRows.count {
            let line = bubbleRows[rOffset].lines[0]
            if chatRole == .systemCenter {
                // 居中系统时间戳若仅含时间/日期，作为只读上下文；若含其它文字仍可按需切分。
                if !looksLikePureTimestamp(line.text) {
                    _ = builder.allocateTextNodes(
                        for: line,
                        regionRole: regionRole,
                        structuralContext: .chat(role: .systemCenter, isSenderName: false, boundFaceID: nil)
                    )
                }
            } else {
                _ = builder.allocateTextNodes(
                    for: line,
                    regionRole: regionRole,
                    structuralContext: .chat(role: chatRole, isSenderName: false, boundFaceID: avatarID)
                )
            }
            bodyLineIndices.append(line.index)
        }

        // 将绑定的头像写入全局候选节点字典，附带邻近昵称或首句摘要。
        if let avatar = matchedAvatar {
            boundAvatarIDs.insert(avatar.id)
            let roleDesc = (chatRole == .incomingLeft) ? "left_avatar" : "right_avatar"
            let nearbySummary: String? = {
                if let sID = senderNodeID, let senderNode = builder.candidatesByID[sID] {
                    return senderNode.surfaceText
                }
                if let firstBodyIdx = bodyLineIndices.first, let masked = builder.maskedByIndex[firstBodyIdx] {
                    return String(masked.text.prefix(24))
                }
                return nil
            }()
            builder.candidatesByID[avatar.id] = RedactionCandidateNode(
                id: avatar.id,
                kind: avatar.kind,
                surfaceText: roleDesc,
                regionRole: regionRole,
                structuralContext: .visual(roleDescription: roleDesc, nearbyText: nearbySummary),
                lineIndex: nil,
                textRange: nil,
                resolvedRegions: [avatar.detection.region],
                referenceLineHeight: 0,
                defaultFastEnabled: true
            )
        }

        let bubble = ChatBubbleBlock(
            role: chatRole,
            avatarID: avatarID,
            senderNodeID: senderNodeID,
            bodyLineIndices: bodyLineIndices,
            bounds: PixelRect(bubbleBounds)
        )
        return (bubble, idx)
    }

    private static func findMatchingAvatar(
        forTopRow row: VisualRow,
        avatars: [VisualAnchor],
        boundIDs: Set<CandidateNodeID>,
        isLeft: Bool,
        medianLineHeight: CGFloat
    ) -> VisualAnchor? {
        let maxHorizDist = medianLineHeight * 3.5
        let minDy = -medianLineHeight * 0.8
        let maxDy = medianLineHeight * 2.2

        var best: (avatar: VisualAnchor, score: CGFloat)?
        for avatar in avatars where !boundIDs.contains(avatar.id) {
            let aRect = avatar.detection.region.rect
            let horizDist = isLeft
                ? (row.bounds.minX - aRect.maxX)
                : (aRect.minX - row.bounds.maxX)
            guard horizDist >= -medianLineHeight * 0.5, horizDist <= maxHorizDist else { continue }

            let dy = row.bounds.minY - aRect.minY
            guard dy >= minDy, dy <= maxDy else { continue }

            let score = abs(dy) + max(0, horizDist) * 0.5
            if best == nil || score < best!.score {
                best = (avatar, score)
            }
        }
        return best?.avatar
    }

    // MARK: - 超密文本（> 400 行）快速线性降级路径

    private static func buildFastLinearGraph(
        ocrLines: [OCRLine],
        orderedVisuals: [VisualAnchor],
        preprocessedLines: [NumberedLine],
        imageSize: CGSize,
        cropRect: PixelRect,
        builder: inout GraphBuilder
    ) -> ScreenSceneGraph {
        var lineIndices: [Int] = []
        lineIndices.reserveCapacity(ocrLines.count)

        for line in ocrLines {
            lineIndices.append(line.index)
            // 超密模式下控制节点数量上限，并统一走无 NLTokenizer 桥接的快速线性切分守住 < 15ms 预算。
            if builder.nextTextNodeIndex < 320 {
                _ = builder.allocateTextNodes(for: line, regionRole: .main, structuralContext: .terminalOrCode)
            }
        }

        var standaloneIDs: [CandidateNodeID] = []
        for visual in orderedVisuals {
            let roleDesc = visual.detection.category == .face ? "face_photo" : "barcode"
            builder.candidatesByID[visual.id] = RedactionCandidateNode(
                id: visual.id,
                kind: visual.kind,
                surfaceText: roleDesc,
                regionRole: .main,
                structuralContext: .visual(roleDescription: roleDesc, nearbyText: nil),
                lineIndex: nil,
                textRange: nil,
                resolvedRegions: [visual.detection.region],
                referenceLineHeight: 0,
                defaultFastEnabled: true
            )
            standaloneIDs.append(visual.id)
        }

        let region = ScreenRegion(
            id: "@R1",
            role: .main,
            bounds: cropRect,
            blocks: [.paragraph(lineIndices: lineIndices, tier: .body)],
            standaloneVisualIDs: standaloneIDs
        )
        return ScreenSceneGraph(
            imageSize: imageSize,
            cropRect: cropRect,
            regions: [region],
            maskedLines: preprocessedLines,
            candidateSpansByLine: builder.candidateSpansByLine,
            candidatesByID: builder.candidatesByID,
            tableColumnsByID: [:]
        )
    }

    // MARK: - 通用几何与文本辅助

    private static func computeMedianLineHeight(_ lines: [OCRLine]) -> CGFloat {
        let heights = lines.map(\.bounds.rect.height).filter { $0 > 0 }.sorted()
        guard !heights.isEmpty else { return 20 }
        return heights[heights.count / 2]
    }

    private static func isVisual(
        _ visualRect: PixelRect,
        inRegion regionBounds: PixelRect,
        cropRect: PixelRect,
        regionCount: Int
    ) -> Bool {
        if regionCount <= 1 { return true }
        let center = CGPoint(x: visualRect.rect.midX, y: visualRect.rect.midY)
        return regionBounds.rect.contains(center) || regionBounds.rect.intersects(visualRect.rect)
    }

    private static func findNearbyText(
        for visualRect: PixelRect,
        in lines: [OCRLine],
        maskedByIndex: [Int: NumberedLine],
        medianLineHeight: CGFloat
    ) -> String? {
        let vRect = visualRect.rect
        let maxVerticalDist = medianLineHeight * 3.5
        var best: (text: String, distance: CGFloat)?

        for line in lines {
            let lRect = line.bounds.rect
            let verticalDist: CGFloat
            if lRect.minY >= vRect.maxY {
                verticalDist = lRect.minY - vRect.maxY
            } else if vRect.minY >= lRect.maxY {
                verticalDist = vRect.minY - lRect.maxY
            } else {
                verticalDist = 0
            }
            guard verticalDist <= maxVerticalDist else { continue }

            let horizCenterDist = abs(lRect.midX - vRect.midX)
            let maxHorizCenterDist = max(vRect.width, lRect.width) * 0.75 + medianLineHeight * 2.0
            guard horizCenterDist <= maxHorizCenterDist else { continue }

            let score = verticalDist + horizCenterDist * 0.25
            let display = (maskedByIndex[line.index]?.text ?? line.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            if best == nil || score < best!.distance {
                best = (display, score)
            }
        }
        return best?.text
    }

    private static let terminalPrefixes: [String] = [
        "$ ", "# ", "> ", "ssh ", "scp ", "curl ", "export ", "git ",
        "docker ", "kubectl ", "SELECT ", "INSERT ", "UPDATE ", "DELETE ",
    ]

    private static let timestampAllowedWords: [String] = [
        "昨天", "今天", "星期", "周", "上午", "下午", "凌晨", "晚上", "AM", "PM", "am", "pm",
    ]

    private static func looksLikeTerminalOrCode(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if terminalPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        if trimmed.contains("root@") || trimmed.contains("admin@") || trimmed.contains("://") {
            return true
        }
        return false
    }

    private static func looksLikePureTimestamp(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 20 else { return false }
        let hasColonOrDate = trimmed.contains(":") || trimmed.contains("年") || trimmed.contains("月") || trimmed.contains("-") || trimmed.contains("/")
        guard hasColonOrDate else { return false }
        var stripped = trimmed
        for word in timestampAllowedWords {
            stripped = stripped.replacingOccurrences(of: word, with: "")
        }
        let nonDateChars = stripped.filter { !($0.isNumber || $0 == ":" || $0 == "-" || $0 == "/" || $0 == " " || $0 == "年" || $0 == "月" || $0 == "日") }
        return nonDateChars.isEmpty
    }
}
