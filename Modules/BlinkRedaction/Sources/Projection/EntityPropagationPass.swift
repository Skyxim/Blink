import CoreGraphics
import Foundation
import BlinkCore

/// 同屏实体一致性传播器（Co-reference Propagation）：
/// 任一通道高置信确认的人名、非公开组织或账号（长度 ≥ 2、非停用词/公共品牌/宏观地名/标签），
/// 自动扫描底层图上其余非受保护文本槽位补全同屏漏检位置，再统一经 `LabelGuard` 过滤，零额外 Token 成本拉升召回率。
public enum EntityPropagationPass {
    /// 可触发同屏传播的确认实体种子。
    public struct ConfirmedEntity: Sendable, Hashable {
        public let text: String
        public let category: SensitiveCategory

        public init(text: String, category: SensitiveCategory) {
            self.text = text
            self.category = category
        }
    }

    private static let propagatableCategories: Set<SensitiveCategory> = [
        .personName, .organization, .custom,
    ]

    public static func propagate(
        seeds: [ConfirmedEntity],
        graph: ScreenTextGraph,
        ruleResult: RuleProjectionResult,
        ocrLines: [OCRLine],
        existingSuggestionIDs: Set<SuggestionID>,
        config: RedactionConfig,
        source: DetectionSource,
        clipRect: PixelRect
    ) -> [RedactionSuggestion] {
        // 1. 过滤合法传播种子（长度 ≥ 2、非纯数字、非空占位、非公共品牌、非宏观地名、非已知字段标签）。
        var uniqueSeeds: [String: ConfirmedEntity] = [:]
        for seed in seeds where propagatableCategories.contains(seed.category) {
            let trimmed = seed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isEligiblePropagationSeed(trimmed) else { continue }
            let key = trimmed.lowercased()
            if uniqueSeeds[key] == nil {
                uniqueSeeds[key] = ConfirmedEntity(text: trimmed, category: seed.category)
            }
        }
        guard !uniqueSeeds.isEmpty else { return [] }

        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })
        var propagatedMatches: [RuleMatch] = []

        // 2. 扫描图上全部非标签缝合文本，寻找精确同屏出现（ASCII 词要求边界完整）。
        for (headID, span) in ruleResult.stitchedSpansByHeadID {
            guard let annotation = ruleResult.annotationsByNodeID[headID],
                  !annotation.isProtectedLabel,
                  !annotation.isEmptyPlaceholder
            else {
                continue
            }

            let logicalText = span.logicalText
            for seed in uniqueSeeds.values {
                let ranges = TextNormalizer.findAllMatches(of: seed.text, in: logicalText, stripWhitespace: false)
                for range in ranges {
                    guard passesBoundaryCheck(range: range, in: logicalText, seedText: seed.text) else {
                        continue
                    }
                    let lineSpans = span.lineSpans(for: range, in: graph, ocrLinesByIndex: linesByIndex)
                    guard !lineSpans.isEmpty else { continue }
                    propagatedMatches.append(
                        RuleMatch(
                            ruleID: "propagation.\(seed.category.rawValue)",
                            category: seed.category,
                            source: source,
                            style: config.resolvedStyle(for: seed.category),
                            reason: "\(DecisionLabelSynthesizer.shortCategoryName(seed.category))（同屏一致）",
                            isEnabled: true,
                            spans: lineSpans,
                            matchedText: String(logicalText[range])
                        )
                    )
                }
            }
        }

        // 3. 统一经过 LabelGuard 确保绝不误伤任何字段标题或表头。
        let guarded = LabelGuard.filterMatches(
            propagatedMatches,
            protected: ruleResult.protectedLabelIndex,
            ocrLinesByIndex: linesByIndex
        )
        guard !guarded.isEmpty else { return [] }

        let merged = RedactionMerger.mergeFastChannel(
            visualDetections: [],
            ruleMatches: guarded,
            ocrLines: ocrLines,
            clipRect: clipRect
        )
        return merged.filter { !existingSuggestionIDs.contains($0.id) }
    }

    private static func isEligiblePropagationSeed(_ text: String) -> Bool {
        let isASCII = text.allSatisfy(\.isASCII)
        if isASCII {
            guard text.count >= 3 else { return false }
        } else {
            guard text.count >= 2 else { return false }
        }
        guard text.count <= 32 else { return false }
        guard text.contains(where: \.isLetter) else { return false }
        guard !PublicEntityGuard.isEmptyPlaceholder(text),
              !PublicEntityGuard.isPublicBrandOrOrganization(text),
              !GeoGranularityClassifier.isPureMacroRegion(text),
              !FieldLabelLexicon.isKnownFieldLabel(text),
              NaturalLanguageNERDetector.passesBasicCandidateFilter(text)
        else {
            return false
        }
        return true
    }

    private static func passesBoundaryCheck(
        range: Range<String.Index>,
        in text: String,
        seedText: String
    ) -> Bool {
        // 纯 ASCII 英文实体必须处于单词边界（避免 "Li" 误命中 "Link" 或 "John" 误命中 "Johnson" 局部）。
        guard seedText.allSatisfy(\.isASCII) else { return true }
        if range.lowerBound > text.startIndex {
            let prev = text[text.index(before: range.lowerBound)]
            if prev.isASCII && (prev.isLetter || prev.isNumber) {
                return false
            }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if next.isASCII && (next.isLetter || next.isNumber) {
                return false
            }
        }
        return true
    }
}
