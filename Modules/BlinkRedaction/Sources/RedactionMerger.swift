import CoreGraphics
import CryptoKit
import Foundation
import BlinkCore

// MARK: - 合并去重与稳定 ID 派生

/// 合并器待处理文本候选（可来自快速规则引擎或语义反查器）。
public struct TextMergeCandidate: Sendable, Hashable {
    public let lineIndex: Int
    public let lineText: String
    public let range: Range<String.Index>
    public let regions: [PixelRect]
    public let lineHeight: CGFloat
    public let category: SensitiveCategory
    public let source: DetectionSource
    public let style: RedactionStyle
    public let reason: String?
    public let isEnabled: Bool
    /// 多处同语义命中合并时携带的总命中次数（用于理由后缀提示）。
    public let occurrenceCount: Int

    public init(
        lineIndex: Int,
        lineText: String,
        range: Range<String.Index>,
        regions: [PixelRect],
        lineHeight: CGFloat,
        category: SensitiveCategory,
        source: DetectionSource,
        style: RedactionStyle,
        reason: String?,
        isEnabled: Bool,
        occurrenceCount: Int = 1
    ) {
        self.lineIndex = lineIndex
        self.lineText = lineText
        self.range = range
        self.regions = regions
        self.lineHeight = lineHeight
        self.category = category
        self.source = source
        self.style = style
        self.reason = reason
        self.isEnabled = isEnabled
        self.occurrenceCount = occurrenceCount
    }
}

/// 负责同行重叠文本合并、视觉区域 IoU ≥ 0.5 合并、文本外扩行高 15% + 边界裁剪与稳定 `SuggestionID` 派生。
public enum RedactionMerger {
    /// 文本区域外扩比例（按行高 15% 向四周留白，避免字形边缘残留）。
    public static let textExpansionRatio: CGFloat = 0.15
    /// 视觉区域合并的最小 IoU 阈值。
    public static let visualIoUThreshold: CGFloat = 0.5
    /// 视觉区域稳定 ID 派生时的坐标量化步长（像素）。
    private static let visualQuantizeStep: CGFloat = 8.0

    // MARK: - 快速通道合并入口

    /// 合并快速通道的视觉检测与结构化规则命中，输出可直接写入 `CaptureDocument` 的规范建议列表。
    public static func mergeFastChannel(
        visualDetections: [VisualDetection],
        ruleMatches: [RuleMatch],
        ocrLines: [OCRLine],
        clipRect: PixelRect
    ) -> [RedactionSuggestion] {
        let mergedVisual = mergeVisualDetections(visualDetections, clipRect: clipRect)
        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })

        var singleLineCandidates: [TextMergeCandidate] = []
        var multiLineSuggestions: [RedactionSuggestion] = []

        for match in ruleMatches {
            if match.spans.count == 1, let span = match.spans.first, let line = linesByIndex[span.lineIndex] {
                let rects = line.pixelRects(for: span.range).filter { !$0.isEmpty }
                guard !rects.isEmpty else { continue }
                singleLineCandidates.append(
                    TextMergeCandidate(
                        lineIndex: line.index,
                        lineText: line.text,
                        range: span.range,
                        regions: rects,
                        lineHeight: line.bounds.rect.height,
                        category: match.category,
                        source: match.source,
                        style: match.style,
                        reason: match.reason,
                        isEnabled: match.isEnabled
                    )
                )
            } else if match.spans.count > 1 {
                // 跨行断开长 Token：为所有片段生成外扩后的合并区域，归入同一条建议。
                var expandedRegions: [PixelRect] = []
                var anchorSignatureParts: [String] = []
                for span in match.spans {
                    guard let line = linesByIndex[span.lineIndex] else { continue }
                    let rects = line.pixelRects(for: span.range).filter { !$0.isEmpty }
                    for rect in rects {
                        let expanded = expandTextRect(rect, lineHeight: line.bounds.rect.height, clipRect: clipRect)
                        if !expanded.isEmpty {
                            expandedRegions.append(expanded)
                        }
                    }
                    let utf16Start = line.text.utf16.distance(from: line.text.startIndex, to: span.range.lowerBound)
                    let utf16End = line.text.utf16.distance(from: line.text.startIndex, to: span.range.upperBound)
                    anchorSignatureParts.append("\(line.index):\(line.text):\(utf16Start)-\(utf16End)")
                }
                guard !expandedRegions.isEmpty else { continue }
                let id = stableID(prefix: "txt", payload: "multiline|\(match.category.rawValue)|\(anchorSignatureParts.joined(separator: "|"))")
                multiLineSuggestions.append(
                    RedactionSuggestion(
                        id: id,
                        regions: expandedRegions,
                        category: match.category,
                        source: match.source,
                        style: match.style,
                        reason: match.reason,
                        isEnabled: match.isEnabled
                    )
                )
            }
        }

        let mergedText = mergeTextCandidates(singleLineCandidates, clipRect: clipRect)
        return deduplicateByID(mergedVisual + mergedText + multiLineSuggestions)
    }

    // MARK: - 语义通道合并入口

    /// 将反查成功的语义结果合并去重，外扩并裁剪到选区边界；同词多处命中合并为一条建议并标明命中次数。
    public static func mergeSemanticResults(
        _ locatedResults: [LocatedSemanticResult],
        engineID: EngineID,
        config: RedactionConfig,
        clipRect: PixelRect
    ) -> [RedactionSuggestion] {
        var singleHitCandidates: [TextMergeCandidate] = []
        var multiHitSuggestions: [RedactionSuggestion] = []

        for result in locatedResults {
            let finding = result.finding
            let style = config.resolvedStyle(for: finding.category)
            let source = DetectionSource.semantic(engineID: engineID.rawValue)

            if result.matches.count == 1, let match = result.matches.first {
                singleHitCandidates.append(
                    TextMergeCandidate(
                        lineIndex: match.lineIndex,
                        lineText: match.lineText,
                        range: match.range,
                        regions: match.regions,
                        lineHeight: match.lineHeight,
                        category: finding.category,
                        source: source,
                        style: style,
                        reason: finding.reason,
                        isEnabled: true
                    )
                )
            } else if result.matches.count > 1 {
                // 同词多处命中全部打码，并在建议清单中合并为一条，附带命中次数提示。
                var expandedRegions: [PixelRect] = []
                var anchorParts: [String] = []
                for match in result.matches {
                    for rect in match.regions {
                        let expanded = expandTextRect(rect, lineHeight: match.lineHeight, clipRect: clipRect)
                        if !expanded.isEmpty {
                            expandedRegions.append(expanded)
                        }
                    }
                    let startUTF16 = match.lineText.utf16.distance(from: match.lineText.startIndex, to: match.range.lowerBound)
                    let endUTF16 = match.lineText.utf16.distance(from: match.lineText.startIndex, to: match.range.upperBound)
                    anchorParts.append("\(match.lineIndex):\(startUTF16)-\(endUTF16)")
                }
                guard !expandedRegions.isEmpty else { continue }
                let id = stableID(
                    prefix: "sem",
                    payload: "\(finding.category.rawValue)|\(finding.exactText)|\(anchorParts.sorted().joined(separator: ","))"
                )
                let baseReason = finding.reason.isEmpty ? "AI 语义识别" : finding.reason
                multiHitSuggestions.append(
                    RedactionSuggestion(
                        id: id,
                        regions: expandedRegions,
                        category: finding.category,
                        source: source,
                        style: style,
                        reason: "\(baseReason)（\(result.matches.count) 处）",
                        isEnabled: true
                    )
                )
            }
        }

        let mergedSingle = mergeTextCandidates(singleHitCandidates, clipRect: clipRect)
        return deduplicateByID(mergedSingle + multiHitSuggestions)
    }

    // MARK: - 文本重叠合并

    /// 合并同一 OCR 行内字符范围重叠的文本候选（高敏类别优先），执行行高 15% 外扩并裁剪。
    public static func mergeTextCandidates(
        _ candidates: [TextMergeCandidate],
        clipRect: PixelRect
    ) -> [RedactionSuggestion] {
        guard !candidates.isEmpty else { return [] }

        let groupedByLine = Dictionary(grouping: candidates, by: \.lineIndex)
        var suggestions: [RedactionSuggestion] = []

        for lineIndex in groupedByLine.keys.sorted() {
            let lineCandidates = groupedByLine[lineIndex]!.sorted { lhs, rhs in
                if lhs.range.lowerBound != rhs.range.lowerBound {
                    return lhs.range.lowerBound < rhs.range.lowerBound
                }
                return lhs.category.sensitivityLevel > rhs.category.sensitivityLevel
            }

            var clusters: [[TextMergeCandidate]] = []
            for candidate in lineCandidates {
                if var lastCluster = clusters.last {
                    let clusterUpperBound = lastCluster.map(\.range.upperBound).max()!
                    // 字符区间严格重叠即合并（相邻不重叠保持独立条目）。
                    if candidate.range.lowerBound < clusterUpperBound {
                        lastCluster.append(candidate)
                        clusters[clusters.count - 1] = lastCluster
                        continue
                    }
                }
                clusters.append([candidate])
            }

            for cluster in clusters {
                guard let primary = pickPrimaryCandidate(in: cluster) else { continue }
                let unionLower = cluster.map(\.range.lowerBound).min()!
                let unionUpper = cluster.map(\.range.upperBound).max()!
                let unionRange = unionLower ..< unionUpper
                let maxLineHeight = cluster.map(\.lineHeight).max() ?? primary.lineHeight

                // 收集并合并重叠像素框，再按行高 15% 外扩并裁剪到选区。
                let rawRegions = cluster.flatMap(\.regions)
                let mergedRawRects = mergeOverlappingRects(rawRegions)
                let finalRegions = mergedRawRects
                    .map { expandTextRect($0, lineHeight: maxLineHeight, clipRect: clipRect) }
                    .filter { !$0.isEmpty }
                guard !finalRegions.isEmpty else { continue }

                let id = stableTextID(
                    category: primary.category,
                    lineIndex: lineIndex,
                    lineText: primary.lineText,
                    range: unionRange
                )
                let mergedEnabled = cluster.contains(where: \.isEnabled)
                let mergedReason = buildMergedReason(primary: primary, cluster: cluster)

                suggestions.append(
                    RedactionSuggestion(
                        id: id,
                        regions: finalRegions,
                        category: primary.category,
                        source: primary.source,
                        style: primary.style,
                        reason: mergedReason,
                        isEnabled: mergedEnabled
                    )
                )
            }
        }

        return suggestions
    }

    // MARK: - 视觉区域 IoU 合并

    /// 合并视觉检测区域（IoU ≥ 0.5 合并为外接并集框），裁剪至选区并派生稳定 ID。
    public static func mergeVisualDetections(
        _ detections: [VisualDetection],
        clipRect: PixelRect
    ) -> [RedactionSuggestion] {
        guard !detections.isEmpty else { return [] }

        var clusters: [[VisualDetection]] = []
        for detection in detections {
            let clippedRect = detection.region.rect.intersection(clipRect.rect)
            guard !clippedRect.isNull, !clippedRect.isEmpty else { continue }
            let clippedDetection = VisualDetection(
                category: detection.category,
                source: detection.source,
                style: detection.style,
                region: PixelRect(clippedRect),
                reason: detection.reason
            )

            var mergedIntoExisting = false
            for idx in clusters.indices {
                if clusters[idx].contains(where: { iou($0.region, clippedDetection.region) >= visualIoUThreshold }) {
                    clusters[idx].append(clippedDetection)
                    mergedIntoExisting = true
                    break
                }
            }
            if !mergedIntoExisting {
                clusters.append([clippedDetection])
            }
        }

        return clusters.compactMap { cluster in
            guard let primary = cluster.max(by: { $0.category.sensitivityLevel < $1.category.sensitivityLevel }) else {
                return nil
            }
            let unionCGRect = cluster.reduce(cluster[0].region.rect) { acc, item in
                acc.union(item.region.rect)
            }.intersection(clipRect.rect)
            guard !unionCGRect.isNull, !unionCGRect.isEmpty else { return nil }

            let finalRect = PixelRect(unionCGRect)
            let id = stableVisualID(category: primary.category, region: finalRect)
            return RedactionSuggestion(
                id: id,
                regions: [finalRect],
                category: primary.category,
                source: primary.source,
                style: primary.style,
                reason: primary.reason,
                isEnabled: true
            )
        }
    }

    // MARK: - 几何与稳定 ID 工具（公开便于单测与 UI 状态保留）

    /// 计算两个规范像素矩形的交并比（IoU）。
    public static func iou(_ lhs: PixelRect, _ rhs: PixelRect) -> CGFloat {
        let a = lhs.rect
        let b = rhs.rect
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else {
            return 0
        }
        let interArea = intersection.width * intersection.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }

    /// 文本区域按行高 15% 外扩，并裁剪至 `clipRect` 边界。
    public static func expandTextRect(
        _ rect: PixelRect,
        lineHeight: CGFloat,
        clipRect: PixelRect
    ) -> PixelRect {
        guard !rect.isEmpty else { return PixelRect(.zero) }
        let effectiveLineHeight = max(lineHeight, rect.rect.height)
        let padding = effectiveLineHeight * textExpansionRatio
        let expanded = rect.rect.insetBy(dx: -padding, dy: -padding)
        let clipped = expanded.intersection(clipRect.rect)
        return clipped.isNull ? PixelRect(.zero) : PixelRect(clipped)
    }

    /// 由 `(类别, 可选行号, 行文本, UTF-16 字符范围)` 派生 SHA-256 截断稳定 ID，
    /// 保证同图多行出现相同文本（如聊天中同一发言人多次发言）拥有独立 ID 且重跑不丢手动开关状态。
    public static func stableTextID(
        category: SensitiveCategory,
        lineIndex: Int? = nil,
        lineText: String,
        range: Range<String.Index>
    ) -> SuggestionID {
        let startUTF16 = lineText.utf16.distance(from: lineText.startIndex, to: range.lowerBound)
        let endUTF16 = lineText.utf16.distance(from: lineText.startIndex, to: range.upperBound)
        if let lineIndex {
            return stableID(prefix: "txt", payload: "\(category.rawValue)|L\(lineIndex)|\(lineText)|\(startUTF16):\(endUTF16)")
        }
        return stableID(prefix: "txt", payload: "\(category.rawValue)|\(lineText)|\(startUTF16):\(endUTF16)")
    }

    /// 由 `(视觉类别, 量化后的区域坐标)` 派生 SHA-256 截断稳定 ID。
    public static func stableVisualID(
        category: SensitiveCategory,
        region: PixelRect
    ) -> SuggestionID {
        let qx = Int((region.rect.minX / visualQuantizeStep).rounded())
        let qy = Int((region.rect.minY / visualQuantizeStep).rounded())
        let qw = Int((region.rect.width / visualQuantizeStep).rounded())
        let qh = Int((region.rect.height / visualQuantizeStep).rounded())
        return stableID(prefix: "vis", payload: "\(category.rawValue)|\(qx),\(qy),\(qw),\(qh)")
    }

    /// 重跑语义通道后，按稳定 `SuggestionID` 恢复用户已手动勾选/取消的开关状态。
    public static func applyingManualOverrides(
        _ suggestions: [RedactionSuggestion],
        overrides: [SuggestionID: Bool]
    ) -> [RedactionSuggestion] {
        guard !overrides.isEmpty else { return suggestions }
        return suggestions.map { item in
            guard let manualState = overrides[item.id] else { return item }
            var copy = item
            copy.isEnabled = manualState
            return copy
        }
    }

    // MARK: - 内部辅助

    static func stableID(prefix: String, payload: String) -> SuggestionID {
        let digest = SHA256.hash(data: Data(payload.utf8))
        let hexPrefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return SuggestionID("\(prefix)-\(hexPrefix)")
    }

    private static func pickPrimaryCandidate(in cluster: [TextMergeCandidate]) -> TextMergeCandidate? {
        cluster.max { lhs, rhs in
            if lhs.category.sensitivityLevel != rhs.category.sensitivityLevel {
                return lhs.category.sensitivityLevel < rhs.category.sensitivityLevel
            }
            // 同敏感级别时优先快速规则来源，保证样式与语义稳定。
            return sourcePriority(lhs.source) < sourcePriority(rhs.source)
        }
    }

    private static func sourcePriority(_ source: DetectionSource) -> Int {
        switch source {
        case .rule: 3
        case .keyword: 2
        case .face, .barcode: 2
        case .semantic: 1
        }
    }

    private static func buildMergedReason(
        primary: TextMergeCandidate,
        cluster: [TextMergeCandidate]
    ) -> String? {
        let distinctSources = Set(cluster.map(\.source))
        let baseReason = primary.reason
        if distinctSources.count > 1, let baseReason, !baseReason.isEmpty {
            return "\(baseReason)（多来源命中）"
        }
        return baseReason
    }

    private static func mergeOverlappingRects(_ rects: [PixelRect]) -> [PixelRect] {
        guard !rects.isEmpty else { return [] }
        let sorted = rects.filter { !$0.isEmpty }.sorted { $0.rect.minX < $1.rect.minX }
        guard var current = sorted.first?.rect else { return [] }
        var merged: [PixelRect] = []

        for item in sorted.dropFirst() {
            if current.intersects(item.rect) {
                current = current.union(item.rect)
            } else {
                merged.append(PixelRect(current))
                current = item.rect
            }
        }
        merged.append(PixelRect(current))
        return merged
    }

    private static func deduplicateByID(_ suggestions: [RedactionSuggestion]) -> [RedactionSuggestion] {
        var seen: Set<SuggestionID> = []
        var unique: [RedactionSuggestion] = []
        unique.reserveCapacity(suggestions.count)
        for item in suggestions {
            if seen.insert(item.id).inserted {
                unique.append(item)
            }
        }
        return unique
    }
}
