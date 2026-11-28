import Foundation
import BlinkCore

// MARK: - 语义结果坐标反查模型

/// 反查到的单处文本命中位置与像素区域。
public struct LocatedMatch: Sendable, Hashable {
    public let lineIndex: Int
    public let lineText: String
    public let range: Range<String.Index>
    public let regions: [PixelRect]
    public let lineHeight: CGFloat

    public init(
        lineIndex: Int,
        lineText: String,
        range: Range<String.Index>,
        regions: [PixelRect],
        lineHeight: CGFloat
    ) {
        self.lineIndex = lineIndex
        self.lineText = lineText
        self.range = range
        self.regions = regions
        self.lineHeight = lineHeight
    }
}

/// 单条 `SemanticFinding` 成功反查后的定位结果（支持同词多处全部命中）。
public struct LocatedSemanticResult: Sendable, Hashable {
    public let finding: SemanticFinding
    public let matches: [LocatedMatch]

    public init(finding: SemanticFinding, matches: [LocatedMatch]) {
        self.finding = finding
        self.matches = matches
    }
}

/// 批量反查汇总：区分已定位结果与定位失败条目（计入 `unlocatedCount`）。
public struct LocatorBatchResult: Sendable, Hashable {
    public let located: [LocatedSemanticResult]
    public let unlocated: [SemanticFinding]

    public var unlocatedCount: Int {
        unlocated.count
    }

    public init(located: [LocatedSemanticResult], unlocated: [SemanticFinding]) {
        self.located = located
        self.unlocated = unlocated
    }
}

// MARK: - 坐标反查器（模型不碰坐标，全部由 OCR 行词级包围盒反查）

/// 按「剔除占位符 → 目标行精确匹配 → 目标行归一化匹配 → 相邻 ±1 行回退」顺序反查语义命中的像素坐标。
public enum RedactionLocator {
    public static func locate(
        findings: [SemanticFinding],
        in lines: [OCRLine]
    ) -> LocatorBatchResult {
        guard !findings.isEmpty else {
            return LocatorBatchResult(located: [], unlocated: [])
        }

        let linesByIndex = Dictionary(uniqueKeysWithValues: lines.map { ($0.index, $0) })
        var located: [LocatedSemanticResult] = []
        var unlocated: [SemanticFinding] = []

        for finding in findings {
            let cleanedQuery = PlaceholderPreprocessor.stripPlaceholders(from: finding.exactText)
            guard !cleanedQuery.isEmpty else {
                // 模型仅返回了已被规则高敏处理的占位符本身（如 ⟦R1⟧），静默丢弃不计入未定位失败。
                continue
            }

            guard let primaryLine = linesByIndex[finding.lineIndex] else {
                unlocated.append(finding)
                continue
            }

            var matchedSpans = matchInLine(query: cleanedQuery, line: primaryLine)

            // 目标行未命中时，回退至相邻 ±1 行尝试匹配（纠正模型偶尔偏移一行的行号误差）。
            if matchedSpans.isEmpty {
                let neighborIndices = [finding.lineIndex - 1, finding.lineIndex + 1]
                for neighborIndex in neighborIndices {
                    guard let neighborLine = linesByIndex[neighborIndex] else { continue }
                    let neighborHits = matchInLine(query: cleanedQuery, line: neighborLine)
                    if !neighborHits.isEmpty {
                        matchedSpans = neighborHits
                        break
                    }
                }
            }

            if matchedSpans.isEmpty {
                unlocated.append(finding)
            } else {
                located.append(LocatedSemanticResult(finding: finding, matches: matchedSpans))
            }
        }

        return LocatorBatchResult(located: located, unlocated: unlocated)
    }

    /// 先精确匹配所有出现位置，若无命中则执行 NFKC + 全半角 + 去空白 + 大小写不敏感归一化匹配。
    private static func matchInLine(query: String, line: OCRLine) -> [LocatedMatch] {
        let exactRanges = findAllExactRanges(of: query, in: line.text)
        let resolvedRanges: [Range<String.Index>]
        if !exactRanges.isEmpty {
            resolvedRanges = exactRanges
        } else {
            resolvedRanges = TextNormalizer.findAllMatches(
                of: query,
                in: line.text,
                stripWhitespace: true
            )
        }

        guard !resolvedRanges.isEmpty else {
            return []
        }

        var locatedMatches: [LocatedMatch] = []
        locatedMatches.reserveCapacity(resolvedRanges.count)
        for range in resolvedRanges {
            let rects = line.pixelRects(for: range).filter { !$0.isEmpty }
            guard !rects.isEmpty else { continue }
            locatedMatches.append(
                LocatedMatch(
                    lineIndex: line.index,
                    lineText: line.text,
                    range: range,
                    regions: rects,
                    lineHeight: line.bounds.rect.height
                )
            )
        }
        return locatedMatches
    }

    private static func findAllExactRanges(of query: String, in text: String) -> [Range<String.Index>] {
        guard !query.isEmpty, !text.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(of: query, range: searchStart ..< text.endIndex)
        {
            ranges.append(found)
            searchStart = found.upperBound
        }
        return ranges
    }
}
