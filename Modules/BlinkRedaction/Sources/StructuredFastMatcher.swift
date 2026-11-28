import CoreGraphics
import Foundation
import BlinkCore

/// 基于 `ScreenSceneGraph` 的零耗时确定性快速通道结构化匹配器。
/// 1. KV 敏感键直驱：遍历 `KeyValueRowBlock`，按敏感键词表直接打码右侧非空、非占位符 `valueNodeIDs`，100% 保护左侧键名；
/// 2. 表格敏感列直驱（保表头）：遍历 `TableBlock.columns`，按敏感列词表直接打码该列数据行 `cellNodeIDs`，强制排除表头行；
/// 3. 快速通道防误报保护：识别表格表头与 KV 左侧键名标签区间，过滤 `NaturalLanguageNERDetector` 在标签上的误报。
public enum StructuredFastMatcher {
    private struct SensitiveLabelPattern: Sendable {
        let category: SensitiveCategory
        let keywords: [String]
        let isEnabledInConfig: @Sendable (RedactionConfig) -> Bool
    }

    /// 按高敏优先排列的敏感键 / 敏感列词表（均已归一化为小写无空白）。
    private static let sensitiveLabelPatterns: [SensitiveLabelPattern] = [
        SensitiveLabelPattern(
            category: .credential,
            keywords: [
                "密码", "口令", "密钥", "私钥", "令牌", "凭证", "授权码", "验证码",
                "secret", "password", "passwd", "pwd", "token", "apikey", "accesskey",
                "privatekey", "passphrase", "credential",
            ],
            isEnabledInConfig: { $0.detectCredentials }
        ),
        SensitiveLabelPattern(
            category: .idNumber,
            keywords: [
                "身份证", "证件号", "证件号码", "护照号", "税号",
                "idcard", "idnumber", "ssn", "passport",
            ],
            isEnabledInConfig: { $0.detectIDNumbers }
        ),
        SensitiveLabelPattern(
            category: .financial,
            keywords: [
                "银行卡", "卡号", "账号", "薪资", "工资", "月薪", "年薪", "实发", "余额",
                "bankcard", "cardnumber", "bankaccount", "salary", "payroll", "balance",
            ],
            isEnabledInConfig: { $0.detectBankCards }
        ),
        SensitiveLabelPattern(
            category: .phone,
            keywords: [
                "手机", "电话", "联系方式", "座机",
                "phone", "mobile", "telephone",
            ],
            isEnabledInConfig: { $0.detectPhones }
        ),
        SensitiveLabelPattern(
            category: .email,
            keywords: [
                "邮箱", "邮件", "email",
            ],
            isEnabledInConfig: { $0.detectEmails }
        ),
        SensitiveLabelPattern(
            category: .address,
            keywords: [
                "收货地址", "联系地址", "家庭地址", "办公地址", "详细地址", "地址", "住址",
                "address",
            ],
            isEnabledInConfig: { $0.enableNaturalLanguageNER }
        ),
        SensitiveLabelPattern(
            category: .personName,
            keywords: [
                "收货人", "联系人", "紧急联系人", "姓名", "员工姓名", "真实姓名", "户名", "开户名", "收款人", "付款人", "持卡人",
                "recipient", "contactname", "fullname", "personname",
            ],
            isEnabledInConfig: { $0.enableNaturalLanguageNER }
        ),
    ]

    /// 对屏幕场景图执行 KV 敏感键直驱与表格敏感列直驱（强制保表头、100% 保护左键名）。
    public static func match(
        in sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine],
        config: RedactionConfig
    ) -> [RuleMatch] {
        guard !sceneGraph.regions.isEmpty else { return [] }
        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })
        var matches: [RuleMatch] = []

        for region in sceneGraph.regions {
            for block in region.blocks {
                switch block {
                case let .keyValueRows(rows):
                    for row in rows {
                        guard let category = matchSensitiveCategory(forLabel: row.keyText, config: config) else {
                            continue
                        }
                        let ruleID = "structured.kv.\(category.rawValue)"
                        let style = config.resolvedStyle(for: category)
                        let reason = "\(row.keyText)（结构化字段）"

                        for nodeID in row.valueNodeIDs {
                            guard let node = sceneGraph.candidatesByID[nodeID],
                                  let lineIndex = node.lineIndex,
                                  let range = node.textRange,
                                  let line = linesByIndex[lineIndex],
                                  isValidRange(range, in: line.text),
                                  isMatchableValueText(node.surfaceText)
                            else {
                                continue
                            }

                            matches.append(
                                RuleMatch(
                                    ruleID: ruleID,
                                    category: category,
                                    source: .rule(ruleID: ruleID),
                                    style: style,
                                    reason: reason,
                                    isEnabled: true,
                                    spans: [LineSpan(lineIndex: lineIndex, range: range)],
                                    matchedText: node.surfaceText
                                )
                            )
                        }
                    }

                case let .table(table):
                    for column in table.columns {
                        guard let category = matchSensitiveCategory(forLabel: column.headerTitle, config: config) else {
                            continue
                        }
                        let ruleID = "structured.table.\(category.rawValue)"
                        let style = config.resolvedStyle(for: category)
                        let headerDisplay = column.headerTitle.hasSuffix("列") ? column.headerTitle : "\(column.headerTitle)列"
                        let reason = "\(headerDisplay)（结构化表格）"

                        // `column.cellNodeIDs` 在构图阶段已强制排除表头行，仅遍历数据行。
                        for nodeID in column.cellNodeIDs {
                            guard let node = sceneGraph.candidatesByID[nodeID],
                                  let lineIndex = node.lineIndex,
                                  let range = node.textRange,
                                  let line = linesByIndex[lineIndex],
                                  isValidRange(range, in: line.text),
                                  isMatchableValueText(node.surfaceText)
                            else {
                                continue
                            }

                            matches.append(
                                RuleMatch(
                                    ruleID: ruleID,
                                    category: category,
                                    source: .rule(ruleID: ruleID),
                                    style: style,
                                    reason: reason,
                                    isEnabled: true,
                                    spans: [LineSpan(lineIndex: lineIndex, range: range)],
                                    matchedText: node.surfaceText
                                )
                            )
                        }
                    }

                case .paragraph, .chatBubble, .terminal:
                    break
                }
            }
        }

        return matches
    }

    /// 根据敏感键/列名归一化结果返回命中的 `SensitiveCategory`（遵循 `RedactionConfig` 各检测项开关）。
    public static func matchSensitiveCategory(
        forLabel rawLabel: String,
        config: RedactionConfig
    ) -> SensitiveCategory? {
        let normalized = normalizeLabel(rawLabel)
        guard !normalized.isEmpty else { return nil }

        for pattern in sensitiveLabelPatterns {
            guard pattern.isEnabledInConfig(config) else { continue }
            for keyword in pattern.keywords {
                if normalized == keyword || normalized.contains(keyword) {
                    return pattern.category
                }
            }
        }
        return nil
    }

    // MARK: - 快速通道防误报保护（屏蔽表格表头与 KV 左侧键名标签上的 NER 误报）

    /// 过滤落在表格表头或 KV 左侧键名标签上的 NER 误报，保留数据行与右侧 Value 上的合法 NER 命中。
    public static func filterProtectedLabelMatches(
        _ matches: [RuleMatch],
        in sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine]
    ) -> [RuleMatch] {
        guard !matches.isEmpty, !sceneGraph.regions.isEmpty else { return matches }

        let protected = collectProtectedLabels(in: sceneGraph, ocrLines: ocrLines)
        guard !protected.wholeLineIndices.isEmpty || !protected.inlineKeyRangesByLine.isEmpty else {
            return matches
        }

        return matches.filter { match in
            for span in match.spans {
                if protected.wholeLineIndices.contains(span.lineIndex) {
                    return false
                }
                if let keyRanges = protected.inlineKeyRangesByLine[span.lineIndex] {
                    let overlapsKey = keyRanges.contains { keyRange in
                        span.range.lowerBound < keyRange.upperBound && keyRange.lowerBound < span.range.upperBound
                    }
                    if overlapsKey {
                        return false
                    }
                }
            }
            return true
        }
    }

    /// 过滤跨越不同 `ScreenRegion` 的跨行长 Token 规则命中，防止侧边栏与主区误拼接。
    public static func filterCrossRegionMatches(
        _ matches: [RuleMatch],
        in sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine]
    ) -> [RuleMatch] {
        guard sceneGraph.regions.count > 1 else { return matches }
        let regionByLine = lineRegionMap(in: sceneGraph, ocrLines: ocrLines)
        return matches.filter { match in
            guard match.spans.count > 1 else { return true }
            let regions = Set(match.spans.compactMap { regionByLine[$0.lineIndex] })
            return regions.count <= 1
        }
    }

    /// 构建 `lineIndex -> regionID` 映射，供 `RuleRedactionEngine` 防止跨区域拼接长 Token。
    public static func lineRegionMap(
        in sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine]
    ) -> [Int: String] {
        var map: [Int: String] = [:]
        for region in sceneGraph.regions {
            for block in region.blocks {
                switch block {
                case let .paragraph(indices, _), let .terminal(indices):
                    for idx in indices { map[idx] = region.id }
                case let .chatBubble(bubble):
                    for idx in bubble.bodyLineIndices { map[idx] = region.id }
                    if let senderID = bubble.senderNodeID, let senderLine = sceneGraph.candidatesByID[senderID]?.lineIndex {
                        map[senderLine] = region.id
                    }
                case let .keyValueRows(rows):
                    for row in rows {
                        map[row.valueLineIndex] = region.id
                    }
                case let .table(table):
                    for col in table.columns {
                        for cellID in col.cellNodeIDs {
                            if let lineIdx = sceneGraph.candidatesByID[cellID]?.lineIndex {
                                map[lineIdx] = region.id
                            }
                        }
                    }
                }
            }
        }

        // 未直接挂在 block 内的行（如表格表头、跨框 KV 左侧键名）按几何中心落点归属对应 Region。
        for line in ocrLines where map[line.index] == nil {
            let center = CGPoint(x: line.bounds.rect.midX, y: line.bounds.rect.midY)
            if let region = sceneGraph.regions.first(where: { $0.bounds.rect.contains(center) }) {
                map[line.index] = region.id
            }
        }
        return map
    }

    // MARK: - 内部辅助

    private struct ProtectedLabelSet {
        var wholeLineIndices: Set<Int> = []
        var inlineKeyRangesByLine: [Int: [Range<String.Index>]] = [:]
    }

    private static func collectProtectedLabels(
        in sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine]
    ) -> ProtectedLabelSet {
        var result = ProtectedLabelSet()
        let linesByIndex = Dictionary(uniqueKeysWithValues: ocrLines.map { ($0.index, $0) })

        for region in sceneGraph.regions {
            for block in region.blocks {
                switch block {
                case let .table(table):
                    // 收集该表全部数据单元格所在行号，再找出落在表格区域内且非数据单元格的行（即表头行）。
                    var dataCellLineIndices: Set<Int> = []
                    for col in table.columns {
                        for cellID in col.cellNodeIDs {
                            if let lineIdx = sceneGraph.candidatesByID[cellID]?.lineIndex {
                                dataCellLineIndices.insert(lineIdx)
                            }
                        }
                    }
                    let headerTitles = Set(table.columns.map { $0.headerTitle.trimmingCharacters(in: .whitespacesAndNewlines) })
                    for line in ocrLines where !dataCellLineIndices.contains(line.index) {
                        let center = CGPoint(x: line.bounds.rect.midX, y: line.bounds.rect.midY)
                        if table.bounds.rect.insetBy(dx: -4, dy: -4).contains(center)
                            || headerTitles.contains(line.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        {
                            result.wholeLineIndices.insert(line.index)
                        }
                    }

                case let .keyValueRows(rows):
                    for row in rows {
                        // 形态 A：内联 KV（`Key: Value`）保护分隔符及其左侧键名区间。
                        if let valueLine = linesByIndex[row.valueLineIndex],
                           let inlineKeyRange = findInlineKeyPrefixRange(in: valueLine.text, keyText: row.keyText)
                        {
                            result.inlineKeyRangesByLine[row.valueLineIndex, default: []].append(inlineKeyRange)
                        } else {
                            // 形态 B：跨框 KV（左框 Key + 右框 Value），保护落在同行左侧的独立键名行。
                            for line in ocrLines where line.index != row.valueLineIndex {
                                let center = CGPoint(x: line.bounds.rect.midX, y: line.bounds.rect.midY)
                                if row.bounds.rect.insetBy(dx: -4, dy: -4).contains(center) {
                                    result.wholeLineIndices.insert(line.index)
                                }
                            }
                        }
                    }

                case .paragraph, .chatBubble, .terminal:
                    break
                }
            }
        }

        return result
    }

    private static func findInlineKeyPrefixRange(
        in lineText: String,
        keyText: String
    ) -> Range<String.Index>? {
        guard !keyText.isEmpty, let keyRange = lineText.range(of: keyText) else {
            return nil
        }
        // 确保键名位于行首（允许前导空白）且紧随冒号或等号分隔符。
        let leading = lineText[lineText.startIndex ..< keyRange.lowerBound].trimmingCharacters(in: .whitespaces)
        guard leading.isEmpty else { return nil }

        var cursor = keyRange.upperBound
        while cursor < lineText.endIndex, lineText[cursor].isWhitespace {
            cursor = lineText.index(after: cursor)
        }
        guard cursor < lineText.endIndex,
              lineText[cursor] == ":" || lineText[cursor] == "：" || lineText[cursor] == "="
        else {
            return nil
        }
        let endOfKey = lineText.index(after: cursor)
        return lineText.startIndex ..< endOfKey
    }

    private static func normalizeLabel(_ raw: String) -> String {
        let stripped = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r:：=*•·"))
        return stripped
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    private static func isMatchableValueText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains("⟦") || trimmed.contains("⟧") { return false }
        if trimmed == "-" || trimmed == "--" || trimmed == "无" || trimmed == "N/A" || trimmed == "n/a" {
            return false
        }
        return true
    }

    private static func isValidRange(_ range: Range<String.Index>, in text: String) -> Bool {
        !range.isEmpty && range.lowerBound >= text.startIndex && range.upperBound <= text.endIndex
    }
}
