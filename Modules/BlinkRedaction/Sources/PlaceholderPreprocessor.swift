import Foundation
import BlinkCore

// MARK: - 高敏占位预处理

/// 占位替换后的语义模型输入与占位映射表。
public struct PreprocessedSemanticInput: Sendable, Hashable {
    /// 已将高敏规则命中替换为 `⟦R1⟧`、`⟦R2⟧` 的带行号文本行。
    public let lines: [NumberedLine]
    /// 占位符到原始敏感文本的映射表（仅用于诊断或日志，禁止回传给模型）。
    public let placeholderMap: [String: String]
    /// 实际完成占位替换的片段数量。
    public let replacedCount: Int

    public init(
        lines: [NumberedLine],
        placeholderMap: [String: String],
        replacedCount: Int
    ) {
        self.lines = lines
        self.placeholderMap = placeholderMap
        self.replacedCount = replacedCount
    }
}

/// 在将 OCR 文本送入本地语义大模型前，把高敏规则命中（凭证、身份证、银行卡）替换为 `⟦R1⟧` 等占位符，
/// 既降低安全护栏误触发概率，也减少高敏明文进入模型上下文。
public enum PlaceholderPreprocessor {
    private static let placeholderRegex = try! NSRegularExpression(pattern: #"⟦R\d+⟧"#, options: [])

    /// 执行高敏占位替换，仅替换 `category.sensitivityLevel == .high` 的规则命中。
    public static func preprocess(
        ocrLines: [OCRLine],
        ruleMatches: [RuleMatch]
    ) -> PreprocessedSemanticInput {
        // 按行收集高敏字符范围。
        var rangesByLine: [Int: [Range<String.Index>]] = [:]
        for match in ruleMatches where match.category.sensitivityLevel == .high {
            for span in match.spans {
                rangesByLine[span.lineIndex, default: []].append(span.range)
            }
        }

        var numberedLines: [NumberedLine] = []
        numberedLines.reserveCapacity(ocrLines.count)
        var placeholderMap: [String: String] = [:]
        var nextPlaceholderID = 1

        for line in ocrLines {
            guard let rawRanges = rangesByLine[line.index], !rawRanges.isEmpty else {
                numberedLines.append(NumberedLine(index: line.index, text: line.text))
                continue
            }

            // 校验边界并合并同行重叠区间。
            let validRanges = rawRanges
                .filter { !$0.isEmpty && $0.lowerBound >= line.text.startIndex && $0.upperBound <= line.text.endIndex }
                .sorted { $0.lowerBound < $1.lowerBound }
            let mergedRanges = mergeOverlappingRanges(validRanges)
            guard !mergedRanges.isEmpty else {
                numberedLines.append(NumberedLine(index: line.index, text: line.text))
                continue
            }

            // 按阅读顺序分配占位编号，再从右往左替换，保证索引不偏移。
            var replacements: [(range: Range<String.Index>, token: String)] = []
            replacements.reserveCapacity(mergedRanges.count)
            for range in mergedRanges {
                let token = "⟦R\(nextPlaceholderID)⟧"
                nextPlaceholderID += 1
                placeholderMap[token] = String(line.text[range])
                replacements.append((range: range, token: token))
            }

            var maskedText = line.text
            for item in replacements.reversed() {
                maskedText.replaceSubrange(item.range, with: item.token)
            }
            numberedLines.append(NumberedLine(index: line.index, text: maskedText))
        }

        return PreprocessedSemanticInput(
            lines: numberedLines,
            placeholderMap: placeholderMap,
            replacedCount: nextPlaceholderID - 1
        )
    }

    /// 剔除模型误返回的 `⟦R1⟧` 类占位符片段；若剔除后仅剩空白则返回空字符串。
    public static func stripPlaceholders(from text: String) -> String {
        guard text.contains("⟦") else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let cleaned = placeholderRegex.stringByReplacingMatches(
            in: text,
            options: [],
            range: nsRange,
            withTemplate: ""
        )
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mergeOverlappingRanges(_ sortedRanges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard var current = sortedRanges.first else { return [] }
        var merged: [Range<String.Index>] = []
        for range in sortedRanges.dropFirst() {
            if range.lowerBound <= current.upperBound {
                if range.upperBound > current.upperBound {
                    current = current.lowerBound ..< range.upperBound
                }
            } else {
                merged.append(current)
                current = range
            }
        }
        merged.append(current)
        return merged
    }
}

// MARK: - 语义推理前置噪音行过滤

/// 在进入本地或远程语义大模型前过滤无意义噪音行，减少无效输入 token 与幻觉输出：
/// - 常规模式（`hasCustomDirective == false`）：过滤纯空白、纯 `⟦Rn⟧` 占位符、纯符号标点及单字符 ASCII 噪音行；
/// - 自定义指令模式（`hasCustomDirective == true`）：仅过滤纯空白与纯 `⟦Rn⟧` 占位符行，防止漏掉用户特殊要求。
public enum SemanticLineFilter {
    /// 过滤不需要送入语义模型的噪音文本行，保持原 `NumberedLine.index` 不变。
    public static func filter(
        _ lines: [NumberedLine],
        hasCustomDirective: Bool
    ) -> [NumberedLine] {
        lines.filter { shouldKeep(lineText: $0.text, hasCustomDirective: hasCustomDirective) }
    }

    /// 判断单行文本是否需要送入语义推理。
    public static func shouldKeep(lineText: String, hasCustomDirective: Bool) -> Bool {
        let trimmed = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let withoutPlaceholders = PlaceholderPreprocessor.stripPlaceholders(from: trimmed)
        guard !withoutPlaceholders.isEmpty else { return false }

        // 用户填写临时指令时仅过滤纯空白与纯占位符行，最大程度保留特殊指令目标。
        if hasCustomDirective {
            return true
        }

        // 常规模式：过滤不含任何字母或数字的纯符号/标点行（如分隔线、箭头、项目符号等）。
        let hasAlphanumeric = withoutPlaceholders.contains { $0.isLetter || $0.isNumber }
        guard hasAlphanumeric else { return false }

        // 常规模式：过滤单字符 ASCII 噪音行（常见于窗口图标、角标、按钮 OCR 残片）。
        if withoutPlaceholders.count == 1, withoutPlaceholders.allSatisfy(\.isASCII) {
            return false
        }

        return true
    }
}
