import Foundation

/// 文本归一化工具：执行 NFKC 兼容分解（含全角转半角）、可选去空白与小写化，
/// 并维护每个归一化字符到原始 `String.Index` 范围的精确映射表。
public enum TextNormalizer {
    /// 归一化结果及回溯原始字符串的索引映射表。
    public struct NormalizedText: Sendable, Equatable {
        /// 归一化后的字符序列（按数组索引定位，避免重复遍历 `String.Index`）。
        public let characters: [Character]
        /// 与 `characters` 等长，记录每个归一化字符对应的原始字符串范围。
        public let originalRanges: [Range<String.Index>]
        /// 归一化后的字符串表示。
        public let string: String

        /// 将归一化字符切片范围还原为原始字符串的 `Range<String.Index>`。
        public func originalRange(for normalizedRange: Range<Int>) -> Range<String.Index>? {
            guard !normalizedRange.isEmpty,
                  normalizedRange.lowerBound >= 0,
                  normalizedRange.upperBound <= originalRanges.count
            else {
                return nil
            }
            let lower = originalRanges[normalizedRange.lowerBound].lowerBound
            let upper = originalRanges[normalizedRange.upperBound - 1].upperBound
            guard lower < upper else {
                return nil
            }
            return lower ..< upper
        }
    }

    /// 对原始字符串执行 NFKC + 全半角归一 + 小写化，可选剔除所有空白字符。
    public static func normalize(_ text: String, stripWhitespace: Bool) -> NormalizedText {
        var chars: [Character] = []
        var ranges: [Range<String.Index>] = []
        chars.reserveCapacity(text.count)
        ranges.reserveCapacity(text.count)

        var currentIndex = text.startIndex
        while currentIndex < text.endIndex {
            let nextIndex = text.index(after: currentIndex)
            let originalRange = currentIndex ..< nextIndex
            let piece = String(text[originalRange])

            // NFKC 兼容映射可统一全角 ASCII/标点/兼容变体，再执行小写化。
            let normalizedPiece = piece.precomposedStringWithCompatibilityMapping.lowercased()
            for ch in normalizedPiece {
                if stripWhitespace, ch.isWhitespace {
                    continue
                }
                chars.append(ch)
                ranges.append(originalRange)
            }

            currentIndex = nextIndex
        }

        return NormalizedText(
            characters: chars,
            originalRanges: ranges,
            string: String(chars)
        )
    }

    /// 在已归一化的文本中查找所有不重叠的目标出现位置，并映射回原始字符串范围。
    public static func findAllMatches(
        of query: String,
        in originalText: String,
        stripWhitespace: Bool
    ) -> [Range<String.Index>] {
        let normalizedQuery = normalize(query, stripWhitespace: stripWhitespace)
        guard !normalizedQuery.characters.isEmpty else {
            return []
        }

        let normalizedSource = normalize(originalText, stripWhitespace: stripWhitespace)
        let needle = normalizedQuery.characters
        let haystack = normalizedSource.characters
        let needleCount = needle.count
        let haystackCount = haystack.count
        guard needleCount <= haystackCount else {
            return []
        }

        var results: [Range<String.Index>] = []
        var pos = 0
        while pos <= haystackCount - needleCount {
            var matched = true
            for offset in 0 ..< needleCount {
                if haystack[pos + offset] != needle[offset] {
                    matched = false
                    break
                }
            }
            if matched {
                if let originalRange = normalizedSource.originalRange(for: pos ..< (pos + needleCount)) {
                    results.append(originalRange)
                }
                pos += needleCount
            } else {
                pos += 1
            }
        }
        return results
    }
}
