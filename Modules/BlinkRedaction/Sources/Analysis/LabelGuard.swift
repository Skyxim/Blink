import Foundation
import BlinkCore
import OSLog

/// 受保护标签区间索引：由内容分析层在 `ScreenTextGraph` 上构建，供 `LabelGuard` 在全通道出口统一扣除。
public struct ProtectedLabelIndex: Sendable, Hashable {
    /// 每个 OCR 行上受保护的字符区间（标签、表头、冒号分隔符与控件）。
    public let protectedRangesByLine: [Int: [Range<String.Index>]]
    /// 受保护的图节点 ID 集合（用于 O(1) 拒绝任何针对标签节点的裁决）。
    public let protectedNodeIDs: Set<GraphNodeID>

    public init(
        protectedRangesByLine: [Int: [Range<String.Index>]] = [:],
        protectedNodeIDs: Set<GraphNodeID> = []
    ) {
        self.protectedRangesByLine = protectedRangesByLine
        self.protectedNodeIDs = protectedNodeIDs
    }

    public var isEmpty: Bool {
        protectedRangesByLine.isEmpty && protectedNodeIDs.isEmpty
    }

    public func isNodeProtected(_ nodeID: GraphNodeID) -> Bool {
        protectedNodeIDs.contains(nodeID)
    }
}

/// 标题零误伤终局守卫（`LabelGuard`）：
/// 位于所有快速通道与语义通道合并前的统一出口。
/// - 命中区间若与受保护标签区间部分重叠，精准扣除标签部分并保留真实值部分；
/// - 命中区间若完全落入受保护标签区间，一律丢弃；
/// - 唯一例外：确定性已知前缀密钥（如 `sk-` / `ghp_` / `AKIA` / JWT）本身完整落在标签位时保留遮罩并记日志，宁可多遮密钥也不漏放凭证。
public enum LabelGuard {
    public static func filterMatches(
        _ matches: [RuleMatch],
        protected: ProtectedLabelIndex,
        ocrLinesByIndex: [Int: OCRLine]
    ) -> [RuleMatch] {
        guard !matches.isEmpty, !protected.protectedRangesByLine.isEmpty else {
            return matches
        }

        var output: [RuleMatch] = []
        output.reserveCapacity(matches.count)

        for match in matches {
            let isKnownPrefixSecret = match.ruleID.hasPrefix("credential.known-prefix")
            var remainingSpans: [LineSpan] = []

            for span in match.spans {
                guard let line = ocrLinesByIndex[span.lineIndex],
                      let protectedRanges = protected.protectedRangesByLine[span.lineIndex],
                      !protectedRanges.isEmpty
                else {
                    remainingSpans.append(span)
                    continue
                }

                let subtracted = subtractRanges(span.range, minus: protectedRanges, in: line.text)
                if subtracted.isEmpty {
                    if isKnownPrefixSecret {
                        BlinkLog.redaction.notice("label guard preserved known-prefix credential overlapping protected label on line \(span.lineIndex)")
                        remainingSpans.append(span)
                    }
                    continue
                }
                for piece in subtracted {
                    remainingSpans.append(LineSpan(lineIndex: span.lineIndex, range: piece))
                }
            }

            guard !remainingSpans.isEmpty else { continue }
            let trimmedText: String
            if remainingSpans.count == 1,
               let only = remainingSpans.first,
               let line = ocrLinesByIndex[only.lineIndex],
               only.range.lowerBound >= line.text.startIndex,
               only.range.upperBound <= line.text.endIndex
            {
                trimmedText = String(line.text[only.range])
            } else {
                trimmedText = match.matchedText
            }

            output.append(
                RuleMatch(
                    ruleID: match.ruleID,
                    category: match.category,
                    source: match.source,
                    style: match.style,
                    reason: match.reason,
                    isEnabled: match.isEnabled,
                    spans: remainingSpans,
                    matchedText: trimmedText
                )
            )
        }

        return output
    }

    /// 扣除单个 `LineSpan` 中的受保护区间，返回清理后的有效值子区间。
    public static func subtractRanges(
        _ source: Range<String.Index>,
        minus exclusions: [Range<String.Index>],
        in text: String
    ) -> [Range<String.Index>] {
        guard source.lowerBound >= text.startIndex,
              source.upperBound <= text.endIndex,
              source.lowerBound < source.upperBound
        else {
            return []
        }

        var pieces: [Range<String.Index>] = [source]
        for exclusion in exclusions {
            guard exclusion.lowerBound >= text.startIndex,
                  exclusion.upperBound <= text.endIndex,
                  exclusion.lowerBound < exclusion.upperBound
            else {
                continue
            }
            var nextPieces: [Range<String.Index>] = []
            for piece in pieces {
                if exclusion.upperBound <= piece.lowerBound || exclusion.lowerBound >= piece.upperBound {
                    nextPieces.append(piece)
                    continue
                }
                if piece.lowerBound < exclusion.lowerBound {
                    nextPieces.append(piece.lowerBound ..< exclusion.lowerBound)
                }
                if exclusion.upperBound < piece.upperBound {
                    nextPieces.append(exclusion.upperBound ..< piece.upperBound)
                }
            }
            pieces = nextPieces
            if pieces.isEmpty { break }
        }

        // 修剪因扣除标签而残留在头部的空白与分隔符。
        return pieces.compactMap { range in
            var lower = range.lowerBound
            var upper = range.upperBound
            while lower < upper, text[lower].isWhitespace || text[lower] == ":" || text[lower] == "：" {
                lower = text.index(after: lower)
            }
            while upper > lower {
                let prev = text.index(before: upper)
                if text[prev].isWhitespace {
                    upper = prev
                } else {
                    break
                }
            }
            return lower < upper ? (lower ..< upper) : nil
        }
    }
}
