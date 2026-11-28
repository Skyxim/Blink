import CoreGraphics
import Foundation
import BlinkCore

/// 纯物理文本切段器（零业务词表）：
/// 1. 在单条 `OCRLine` 内按「宽空白 / 制表符 / 管道符 / 明显字符像素间隙」切开横向粘连片段；
/// 2. 在每个片段内按纯标点规则切开显式 `:` / `：`（排除时间、比例、URL、IPv6、Windows 盘符与 `::`），
///    并记录 `inlineRight` 紧邻对关系，解决单行双 KV 粘连问题。
public enum SegmentSplitter {
    /// 单条 OCR 行切分后的物理片段及显式内联配对索引。
    public struct SplitLineOutput: Sendable {
        public let fragments: [PhysicalSegment]
        /// 同行由显式冒号切出的 `(leftLocalIndex, rightLocalIndex)` 紧邻对。
        public let inlinePairs: [(leftIndex: Int, rightIndex: Int)]

        public init(fragments: [PhysicalSegment], inlinePairs: [(leftIndex: Int, rightIndex: Int)]) {
            self.fragments = fragments
            self.inlinePairs = inlinePairs
        }
    }

    public struct PhysicalSegment: Sendable {
        public let fragment: TextFragment
        public let bounds: PixelRect

        public init(fragment: TextFragment, bounds: PixelRect) {
            self.fragment = fragment
            self.bounds = bounds
        }
    }

    /// 对单条 `OCRLine` 执行纯物理切段。
    public static func split(line: OCRLine) -> SplitLineOutput {
        let text = line.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SplitLineOutput(fragments: [], inlinePairs: [])
        }

        // 第一步：按宽空白、制表符或明显像素间隙切分粗段。
        let coarseRanges = splitByWideGaps(in: line)

        // 第二步：在每个粗段内部按纯标点规则扫描显式 `:` / `：` 切出内联键/值对。
        var segments: [PhysicalSegment] = []
        var inlinePairs: [(leftIndex: Int, rightIndex: Int)] = []

        for coarseRange in coarseRanges {
            let subResult = splitByExplicitColons(in: line, range: coarseRange)
            let baseIndex = segments.count
            segments.append(contentsOf: subResult.fragments)
            for pair in subResult.inlinePairs {
                inlinePairs.append((baseIndex + pair.leftIndex, baseIndex + pair.rightIndex))
            }
        }

        return SplitLineOutput(fragments: segments, inlinePairs: inlinePairs)
    }

    // MARK: - 1. 宽空白与像素间隙切分

    private static func splitByWideGaps(in line: OCRLine) -> [Range<String.Index>] {
        let text = line.text
        var ranges: [Range<String.Index>] = []

        // 优先识别连续 >= 2 空格、制表符或带空白包裹的管道分隔符 ` | ` / `｜`。
        var segmentStart = text.startIndex
        var cursor = text.startIndex

        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "\t" || ch == "｜" {
                if let trimmed = trimWhitespace(segmentStart ..< cursor, in: text) {
                    ranges.append(trimmed)
                }
                cursor = text.index(after: cursor)
                segmentStart = cursor
                continue
            }

            if ch == "|" {
                let prevIsSpace = cursor > text.startIndex && text[text.index(before: cursor)].isWhitespace
                let nextIdx = text.index(after: cursor)
                let nextIsSpace = nextIdx < text.endIndex && text[nextIdx].isWhitespace
                if prevIsSpace || nextIsSpace {
                    if let trimmed = trimWhitespace(segmentStart ..< cursor, in: text) {
                        ranges.append(trimmed)
                    }
                    cursor = nextIdx
                    segmentStart = cursor
                    continue
                }
            }

            if ch == " " || ch == "\u{00A0}" || ch == "\u{3000}" {
                var spaceEnd = text.index(after: cursor)
                var spaceCount = ch == "\u{3000}" ? 2 : 1
                while spaceEnd < text.endIndex {
                    let nextCh = text[spaceEnd]
                    if nextCh == " " || nextCh == "\u{00A0}" {
                        spaceCount += 1
                        spaceEnd = text.index(after: spaceEnd)
                    } else if nextCh == "\u{3000}" || nextCh == "\t" {
                        spaceCount += 2
                        spaceEnd = text.index(after: spaceEnd)
                    } else {
                        break
                    }
                }
                if spaceCount >= 2 {
                    if let trimmed = trimWhitespace(segmentStart ..< cursor, in: text) {
                        ranges.append(trimmed)
                    }
                    cursor = spaceEnd
                    segmentStart = spaceEnd
                    continue
                }
                cursor = spaceEnd
                continue
            }

            cursor = text.index(after: cursor)
        }

        if let tail = trimWhitespace(segmentStart ..< text.endIndex, in: text) {
            ranges.append(tail)
        }

        // 若单段内仍存在显著视觉像素间隙（Vision 把左右两列粘在同一 OCRLine 里且仅隔单空格），做几何二次切分。
        var refined: [Range<String.Index>] = []
        for range in ranges {
            refined.append(contentsOf: splitByPixelGapsIfNeeded(in: line, range: range))
        }
        return refined
    }

    private static func splitByPixelGapsIfNeeded(
        in line: OCRLine,
        range: Range<String.Index>
    ) -> [Range<String.Index>] {
        let text = line.text
        // 仅在包含空格的位置探测像素间隙（避免打断单词或中文连续字）。
        var spaceIndices: [String.Index] = []
        var idx = range.lowerBound
        while idx < range.upperBound {
            if text[idx] == " " {
                spaceIndices.append(idx)
            }
            idx = text.index(after: idx)
        }
        guard !spaceIndices.isEmpty else { return [range] }

        let lineHeight = max(8, line.bounds.rect.height)
        // 间隙超过 2.2 倍行高即认为是跨栏/双列视觉分隔。
        let gapThreshold = lineHeight * 2.2

        var splitPoints: [String.Index] = []
        for spaceIdx in spaceIndices {
            guard spaceIdx > range.lowerBound else { continue }
            let nextIdx = text.index(after: spaceIdx)
            guard nextIdx < range.upperBound else { continue }

            let leftCharIdx = text.index(before: spaceIdx)
            let leftRect = unionRect(of: line.pixelRects(for: leftCharIdx ..< spaceIdx))
            let rightRect = unionRect(of: line.pixelRects(for: nextIdx ..< text.index(after: nextIdx)))
            guard !leftRect.isEmpty, !rightRect.isEmpty else { continue }

            let pixelGap = rightRect.rect.minX - leftRect.rect.maxX
            if pixelGap >= gapThreshold {
                splitPoints.append(spaceIdx)
            }
        }

        guard !splitPoints.isEmpty else { return [range] }

        var output: [Range<String.Index>] = []
        var currentStart = range.lowerBound
        for splitIdx in splitPoints {
            if let piece = trimWhitespace(currentStart ..< splitIdx, in: text) {
                output.append(piece)
            }
            currentStart = text.index(after: splitIdx)
        }
        if let tail = trimWhitespace(currentStart ..< range.upperBound, in: text) {
            output.append(tail)
        }
        return output.isEmpty ? [range] : output
    }

    // MARK: - 2. 显式内联冒号扫描（支持单段内多个 KV）

    private static func splitByExplicitColons(
        in line: OCRLine,
        range: Range<String.Index>
    ) -> SplitLineOutput {
        let text = line.text
        let colonPositions = findValidDelimiterPositions(in: text, within: range)
        guard !colonPositions.isEmpty else {
            return SplitLineOutput(fragments: [makeSegment(line: line, range: range, delimiterEndIndex: nil)], inlinePairs: [])
        }

        // 若单段内有多个合法冒号（例如 "姓名: 张三 手机号: 13800138000"），回溯每个非首冒号前紧邻的标签起始边界。
        var pairStarts: [(keyStart: String.Index, colonIdx: String.Index)] = []
        for (order, colonIdx) in colonPositions.enumerated() {
            if order == 0 {
                let keyStart = range.lowerBound
                guard isPlausibleDelimiterKey(text[keyStart ..< colonIdx]) else { continue }
                pairStarts.append((keyStart, colonIdx))
            } else {
                let prevColon = pairStarts.last?.colonIdx ?? range.lowerBound
                let searchLower = text.index(after: prevColon)
                guard let keyStart = inferInlineKeyStart(in: text, searchRange: searchLower ..< colonIdx) else {
                    continue
                }
                guard isPlausibleDelimiterKey(text[keyStart ..< colonIdx]) else { continue }
                pairStarts.append((keyStart, colonIdx))
            }
        }

        guard !pairStarts.isEmpty else {
            return SplitLineOutput(fragments: [makeSegment(line: line, range: range, delimiterEndIndex: nil)], inlinePairs: [])
        }

        var segments: [PhysicalSegment] = []
        var inlinePairs: [(leftIndex: Int, rightIndex: Int)] = []

        for (i, item) in pairStarts.enumerated() {
            let colonAfter = text.index(after: item.colonIdx)
            let valueLimit = (i + 1 < pairStarts.count) ? pairStarts[i + 1].keyStart : range.upperBound

            guard let keyTrimmed = trimWhitespace(item.keyStart ..< colonAfter, in: text) else {
                continue
            }
            let keySegmentIndex = segments.count
            segments.append(makeSegment(line: line, range: keyTrimmed, delimiterEndIndex: colonAfter))

            if let valueTrimmed = trimWhitespace(colonAfter ..< valueLimit, in: text) {
                let valueSegmentIndex = segments.count
                segments.append(makeSegment(line: line, range: valueTrimmed, delimiterEndIndex: nil))
                inlinePairs.append((leftIndex: keySegmentIndex, rightIndex: valueSegmentIndex))
            }
        }

        if segments.isEmpty {
            return SplitLineOutput(fragments: [makeSegment(line: line, range: range, delimiterEndIndex: nil)], inlinePairs: [])
        }
        return SplitLineOutput(fragments: segments, inlinePairs: inlinePairs)
    }

    /// 查找段内所有语法上可能是键值分隔符的 `:` / `：` 位置，排除时间、比例、URL、IPv6、Windows 盘符与 `::`。
    private static func findValidDelimiterPositions(
        in text: String,
        within range: Range<String.Index>
    ) -> [String.Index] {
        var positions: [String.Index] = []
        var idx = range.lowerBound

        while idx < range.upperBound {
            let ch = text[idx]
            if ch == ":" || ch == "：" {
                if isValidKeyValueColon(at: idx, in: text, within: range) {
                    positions.append(idx)
                }
            }
            idx = text.index(after: idx)
        }
        return positions
    }

    private static func isValidKeyValueColon(
        at idx: String.Index,
        in text: String,
        within range: Range<String.Index>
    ) -> Bool {
        guard idx > range.lowerBound else { return false }
        let prevIdx = text.index(before: idx)
        let prevChar = text[prevIdx]
        let nextIdx = text.index(after: idx)
        let nextChar: Character? = nextIdx < range.upperBound ? text[nextIdx] : nil

        // 排除 `::`（IPv6 或代码作用域）。
        if prevChar == ":" || nextChar == ":" {
            return false
        }

        // 排除 URL `://`（如 https://、file://）。
        if nextChar == "/" {
            let next2 = text.index(after: nextIdx)
            if next2 < range.upperBound, text[next2] == "/" {
                return false
            }
        }

        // 排除 Windows 盘符路径 `C:\`、`D:\`。
        if nextChar == "\\", prevChar.isASCII, prevChar.isLetter {
            if prevIdx == range.lowerBound || text[text.index(before: prevIdx)].isWhitespace {
                return false
            }
        }

        // 排除时间 `14:32`、比例 `1:2`、端口 `host:8080`、IPv6 十六进制段。
        if text[idx] == ":", let nextChar, nextChar.isNumber {
            if prevChar.isNumber {
                return false
            }
            // 形如 `localhost:8080` 或 `127.0.0.1:3000`（紧邻数字且无空格，且前导是 ASCII 主机字符）。
            if prevChar.isASCII, (prevChar.isLetter || prevChar.isNumber || prevChar == "." || prevChar == "]") {
                return false
            }
        }

        // 排除 IPv6（含两个及以上半角冒号且两侧为十六进制字符）。
        if text[idx] == ":", isHexChar(prevChar), let nextChar, isHexChar(nextChar) {
            let slice = text[range]
            if slice.filter({ $0 == ":" }).count >= 2 {
                return false
            }
        }

        return true
    }

    /// 在多内联 KV 场景中（如 `"姓名: 张三 手机号: 138..."`），从第二个冒号向左回溯最近空白/分号/斜杠边界作为第二个键起点。
    private static func inferInlineKeyStart(
        in text: String,
        searchRange: Range<String.Index>
    ) -> String.Index? {
        guard searchRange.lowerBound < searchRange.upperBound else { return nil }
        // 跳过冒号前紧贴的可选空格。
        var end = searchRange.upperBound
        while end > searchRange.lowerBound {
            let prev = text.index(before: end)
            if text[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        guard end > searchRange.lowerBound else { return nil }

        // 向左找到最近分隔边界（空白、逗号、分号、斜杠或竖线）。
        var cursor = end
        var wordCount = 0
        var lastBoundary: String.Index?

        while cursor > searchRange.lowerBound {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if ch == ";" || ch == "；" || ch == "," || ch == "，" || ch == "|" || ch == "｜" || ch == "\t" {
                lastBoundary = cursor
                break
            }
            if ch.isWhitespace {
                // 英文双词键名（如 `First Name` / `Phone Number`）允许最多跨 1 个单空格，但前提是前一个词也是字母短词。
                wordCount += 1
                let candidate = String(text[cursor ..< end])
                let candidateIsASCII = candidate.allSatisfy { $0.isASCII }
                if !candidateIsASCII || wordCount >= 2 {
                    lastBoundary = cursor
                    break
                }
                lastBoundary = cursor
            }
            cursor = prev
        }

        guard let boundary = lastBoundary, boundary > searchRange.lowerBound else {
            return nil
        }
        // 确保前一个值至少留有 1 个非空字符，防止吃空前一个值。
        let prefixValue = text[searchRange.lowerBound ..< boundary].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefixValue.isEmpty else { return nil }
        return boundary
    }

    /// 纯形态校验：不查任何业务词表，仅检查冒号前文本在长度与标点形态上是否可能是键名。
    private static func isPlausibleDelimiterKey(_ rawKey: Substring) -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 20 else { return false }
        // 不能包含句末标点或过多数字（排除长句子与带冒号日志前缀）。
        let forbidden: Set<Character> = ["。", "！", "？", "!", "?", "；", ";"]
        if trimmed.contains(where: { forbidden.contains($0) }) {
            return false
        }
        let digitCount = trimmed.filter(\.isNumber).count
        if digitCount > 2 {
            return false
        }
        return true
    }

    // MARK: - 辅助工具

    private static func makeSegment(
        line: OCRLine,
        range: Range<String.Index>,
        delimiterEndIndex: String.Index?
    ) -> PhysicalSegment {
        let rect = unionRect(of: line.pixelRects(for: range))
        let effectiveBounds = rect.isEmpty ? line.bounds : rect
        let fragment = TextFragment(
            lineIndex: line.index,
            range: range,
            text: String(line.text[range]),
            isVisionTitle: line.isTitle,
            shouldWrapToNextLine: line.shouldWrapToNextLine,
            delimiterEndIndex: delimiterEndIndex
        )
        return PhysicalSegment(fragment: fragment, bounds: effectiveBounds)
    }

    private static func trimWhitespace(
        _ range: Range<String.Index>,
        in text: String
    ) -> Range<String.Index>? {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, text[lower].isWhitespace {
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

    private static func unionRect(of rects: [PixelRect]) -> PixelRect {
        let valid = rects.filter { !$0.isEmpty }
        guard var union = valid.first?.rect else { return PixelRect(.zero) }
        for rect in valid.dropFirst() {
            union = union.union(rect.rect)
        }
        return PixelRect(union)
    }

    private static func isHexChar(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isNumber || ("a" ... "f").contains(ch) || ("A" ... "F").contains(ch)
    }
}
