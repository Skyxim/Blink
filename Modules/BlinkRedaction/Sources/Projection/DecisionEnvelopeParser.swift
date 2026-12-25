import Foundation
import BlinkCore

// MARK: - 分组 JSON 解析结果模型

/// AI 返回的局部子片段裁决（用于长段落/聊天正文/终端行只打码局部片段）。
public struct ParsedSpanDecision: Sendable, Hashable {
    public let slotID: Int?
    public let text: String
    public let category: SensitiveCategory
    public let confidence: Float

    public init(slotID: Int?, text: String, category: SensitiveCategory, confidence: Float = 1.0) {
        self.slotID = slotID
        self.text = text
        self.category = category
        self.confidence = confidence
    }
}

/// 决策响应解析状态：明确区分合法无命中与未完成/畸形输出，避免把失败静默当作安全。
public enum DecisionParseStatus: Sendable, Hashable {
    case complete
    case noFindings
    case invalid(String)
    case truncated
    case incomplete(expectedIDs: [Int], missingIDs: [Int], duplicateIDs: [Int])

    public var isUsable: Bool {
        switch self {
        case .complete, .noFindings:
            return true
        case .invalid, .truncated, .incomplete:
            return false
        }
    }
}

/// 经 L0–L2 容错解析后的结构化决策信封（进入 `DecisionVerifier` 执行 L3–L5 校验）。
public struct ParsedDecisionEnvelope: Sendable, Hashable {
    public struct SlotHit: Sendable, Hashable {
        public let slotID: Int
        public let category: SensitiveCategory
        public let confidence: Float

        public init(slotID: Int, category: SensitiveCategory, confidence: Float = 1.0) {
            self.slotID = slotID
            self.category = category
            self.confidence = confidence
        }
    }

    public struct ColumnHit: Sendable, Hashable {
        public let handle: String
        public let category: SensitiveCategory?
        public let confidence: Float

        public init(handle: String, category: SensitiveCategory? = nil, confidence: Float = 1.0) {
            self.handle = handle
            self.category = category
            self.confidence = confidence
        }
    }

    public let slotHits: [SlotHit]
    public let spanHits: [ParsedSpanDecision]
    public let columnHits: [ColumnHit]
    public let keepSlotIDs: [Int]
    /// 命中解析层级：`1` = 标准分组 JSON，`2` = 形态兼容/同义词回退，`0` = 无有效内容。
    public let parsedLayer: Int
    /// 解析是否完整。非法/截断/缺项/重复响应不能被当作“无敏感内容”。
    public let parseStatus: DecisionParseStatus
    /// 无法定位或无法解释的条目数量，供管线上报降级，避免静默漏打码。
    public let discardedEntryCount: Int

    public init(
        slotHits: [SlotHit] = [],
        spanHits: [ParsedSpanDecision] = [],
        columnHits: [ColumnHit] = [],
        keepSlotIDs: [Int] = [],
        parsedLayer: Int = 0,
        parseStatus: DecisionParseStatus? = nil,
        discardedEntryCount: Int = 0
    ) {
        self.slotHits = slotHits
        self.spanHits = spanHits
        self.columnHits = columnHits
        self.keepSlotIDs = keepSlotIDs
        self.parsedLayer = parsedLayer
        if let parseStatus {
            self.parseStatus = parseStatus
        } else if !slotHits.isEmpty || !spanHits.isEmpty || !columnHits.isEmpty || !keepSlotIDs.isEmpty {
            self.parseStatus = .complete
        } else {
            self.parseStatus = parsedLayer == 0 ? .invalid("未找到有效的决策 JSON") : .noFindings
        }
        self.discardedEntryCount = discardedEntryCount
    }

    public var isEmpty: Bool {
        slotHits.isEmpty && spanHits.isEmpty && columnHits.isEmpty && keepSlotIDs.isEmpty
    }
}

// MARK: - L0–L2 多层容错解析器

/// 解析 AI 返回的英文分组 JSON 决策信封：
/// - L0：剥离 `<think>...</think>` 思考块、Markdown 代码围栏与前后闲聊，括号配平提取首个 JSON 负载；
/// - L1：严格解码标准分组 JSON（`{"person_name":[1,4],"spans":[...],"columns":["c3"],"keep":[3]}`）；
/// - L2：形态兼容兜底（支持 `[{"id":3,"type":"phone"}]`、`{"3":"phone"}`、`{"人名":[1,3]}`、`["#3 phone"]` 等漂移形态）。
public enum DecisionEnvelopeParser {
    /// 英文协议键与中英文同义类别名映射表。
    public static func mapCategory(_ raw: String) -> SensitiveCategory? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"[\s\-_]+"#, with: "", options: .regularExpression)
        switch normalized {
        case "personname", "person", "name", "人名", "姓名", "昵称", "联系人", "p":
            return .personName
        case "phone", "mobile", "tel", "telephone", "电话", "手机", "手机号", "m":
            return .phone
        case "email", "mail", "邮箱", "电子邮箱", "e":
            return .email
        case "address", "addr", "location", "地址", "住址", "详细地址", "详细住址", "a":
            return .address
        case "idnumber", "idcard", "ssn", "passport", "证件", "证件号", "身份证", "身份证号", "i":
            return .idNumber
        case "account", "money", "financial", "finance", "bankcard", "salary", "amount", "金额", "薪资", "银行卡", "卡号", "账号", "财务", "f":
            return .financial
        case "credential", "secret", "password", "token", "apikey", "key", "密钥", "密码", "凭证", "令牌", "c":
            return .credential
        case "internalhost", "host", "ip", "ipv4", "ipv6", "domain", "内网", "主机", "内网主机", "h":
            return .internalHost
        case "organization", "org", "company", "group", "组织", "机构", "公司", "群名", "o":
            return .organization
        case "faceorqr", "face", "avatar", "头像", "人脸", "v":
            return .face
        case "barcode", "qr", "qrcode", "二维码", "条码":
            return .barcode
        case "other", "custom", "其他", "自定义", "u":
            return .custom
        default:
            return nil
        }
    }

    /// 解析任意原始模型输出文本。
    public static func parse(_ rawOutput: String) -> ParsedDecisionEnvelope {
        let cleaned = stripThinkingAndFences(rawOutput)
        guard !cleaned.isEmpty else { return ParsedDecisionEnvelope() }

        // 只有紧凑决策文本才进入宽松兜底，解释性自然语言不得把正文数字误当成槽位。
        let looseCandidateAllowed = cleaned.count <= 512
            && (cleaned.contains("#") || cleaned.contains("N") || cleaned.contains("n")
                || cleaned.contains(":") || cleaned.contains("："))

        // 提取首个括号配平的 JSON 对象或数组。
        if let jsonSnippet = extractFirstBalancedJSON(from: cleaned),
           let data = jsonSnippet.data(using: .utf8),
           let jsonObj = try? JSONSerialization.jsonObject(with: data)
        {
            if let dict = jsonObj as? [String: Any] {
                if let l1 = parseGroupedObject(dict) {
                    return l1
                }
                if let l2 = parseCompatibleDictionary(dict) {
                    return l2
                }
            } else if let array = jsonObj as? [Any] {
                if let l2 = parseCompatibleArray(array) {
                    return l2
                }
            }
        }

        // L2 文本兜底：解析诸如 "#1 person_name" 或 "人名: #1, #4"。
        guard looseCandidateAllowed else {
            return ParsedDecisionEnvelope(parsedLayer: 0, parseStatus: .invalid("模型输出不是可用的决策 JSON"))
        }
        return parseLooseTextFallback(cleaned)
    }

    /// 基于真实发送的投影槽位校验完整性；列级答案覆盖其全部数据格，不要求每个单元格再回答。
    public static func reconcile(
        _ envelope: ParsedDecisionEnvelope,
        projection: AIProjection,
        requireComplete: Bool = true
    ) -> ParsedDecisionEnvelope {
        guard envelope.parseStatus.isUsable else { return envelope }
        if !requireComplete { return envelope }
        var expected = Set(projection.slotsByID.keys)
        expected.formUnion(
            projection.rawFallbackLineIndices.map { AIInputCompletenessValidator.rawLineID(for: $0) }
        )
        var answered: Set<Int> = []
        var duplicates: Set<Int> = []
        func record(_ id: Int) {
            guard expected.contains(id) else { return }
            if !answered.insert(id).inserted { duplicates.insert(id) }
        }
        envelope.slotHits.forEach { record($0.slotID) }
        envelope.keepSlotIDs.forEach(record)
        envelope.spanHits.compactMap(\.slotID).forEach(record)
        for column in envelope.columnHits {
            guard let resolved = projection.columnsByHandle[column.handle] else {
                return ParsedDecisionEnvelope(
                    slotHits: envelope.slotHits,
                    spanHits: envelope.spanHits,
                    columnHits: envelope.columnHits,
                    keepSlotIDs: envelope.keepSlotIDs,
                    parsedLayer: envelope.parsedLayer,
                    parseStatus: .invalid("列决策引用了不存在的列句柄：\(column.handle)")
                )
            }
            resolved.slotIDs.forEach(record)
        }
        let missing = expected.subtracting(answered).sorted()
        if !duplicates.isEmpty || !missing.isEmpty {
            return ParsedDecisionEnvelope(
                slotHits: envelope.slotHits,
                spanHits: envelope.spanHits,
                columnHits: envelope.columnHits,
                keepSlotIDs: envelope.keepSlotIDs,
                parsedLayer: envelope.parsedLayer,
                parseStatus: .incomplete(
                    expectedIDs: expected.sorted(),
                    missingIDs: missing,
                    duplicateIDs: duplicates.sorted()
                )
            )
        }
        return envelope
    }

    /// 解析后按本次实际发送的槽位/原始行 ID 核对完整性；未知 ID 仅由 verifier 丢弃，不能代表漏答。
    public static func reconcile(
        _ envelope: ParsedDecisionEnvelope,
        expectedIDs: Set<Int>,
        requireComplete: Bool = true
    ) -> ParsedDecisionEnvelope {
        guard envelope.parseStatus.isUsable else { return envelope }
        if !requireComplete { return envelope }
        let expected = expectedIDs
        var answered: Set<Int> = []
        var duplicateIDs: Set<Int> = []
        for hit in envelope.slotHits {
            if expected.contains(hit.slotID) {
                if !answered.insert(hit.slotID).inserted { duplicateIDs.insert(hit.slotID) }
            }
        }
        for id in envelope.keepSlotIDs where expected.contains(id) {
            if !answered.insert(id).inserted { duplicateIDs.insert(id) }
        }
        for span in envelope.spanHits {
            guard let id = span.slotID, expected.contains(id) else { continue }
            if !answered.insert(id).inserted { duplicateIDs.insert(id) }
        }
        for column in envelope.columnHits {
            // 列级答案覆盖所有数据格；不参与槽位级完整性统计，但要求列句柄至少可识别。
            if column.handle.isEmpty {
                return ParsedDecisionEnvelope(
                    slotHits: envelope.slotHits,
                    spanHits: envelope.spanHits,
                    columnHits: envelope.columnHits,
                    keepSlotIDs: envelope.keepSlotIDs,
                    parsedLayer: envelope.parsedLayer,
                    parseStatus: .invalid("列决策句柄为空")
                )
            }
        }
        let missing = expected.subtracting(answered).sorted()
        if !duplicateIDs.isEmpty || !missing.isEmpty {
            return ParsedDecisionEnvelope(
                slotHits: envelope.slotHits,
                spanHits: envelope.spanHits,
                columnHits: envelope.columnHits,
                keepSlotIDs: envelope.keepSlotIDs,
                parsedLayer: envelope.parsedLayer,
                parseStatus: .incomplete(
                    expectedIDs: expected.sorted(),
                    missingIDs: missing,
                    duplicateIDs: duplicateIDs.sorted()
                )
            )
        }
        return envelope
    }

    // MARK: - L0 清洗

    static func stripThinkingAndFences(_ raw: String) -> String {
        var text = raw
        // 移除 `<think>...</think>` 或未闭合的 `<think>...` 思考块。
        if let regex = try? NSRegularExpression(pattern: #"<think>[\s\S]*?</think>"#, options: [.caseInsensitive]) {
            let range = NSRange(text.startIndex ..< text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        if let openThink = text.range(of: "<think>", options: .caseInsensitive) {
            text = String(text[..<openThink.lowerBound])
        }

        // 移除 Markdown 代码围栏标记（保留围栏内 JSON）。
        if let fenceRegex = try? NSRegularExpression(pattern: #"```(?:json)?\s*([\s\S]*?)```"#, options: [.caseInsensitive]),
           let match = fenceRegex.firstMatch(in: text, options: [], range: NSRange(text.startIndex ..< text.endIndex, in: text)),
           let inner = Range(match.range(at: 1), in: text)
        {
            text = String(text[inner])
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractFirstBalancedJSON(from text: String) -> String? {
        guard let startIdx = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else {
            return nil
        }
        let openChar = text[startIdx]
        let closeChar: Character = (openChar == "{") ? "}" : "]"

        var depth = 0
        var inString = false
        var escaped = false
        var cursor = startIdx

        while cursor < text.endIndex {
            let ch = text[cursor]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == openChar {
                    depth += 1
                } else if ch == closeChar {
                    depth -= 1
                    if depth == 0 {
                        return String(text[startIdx ... cursor])
                    }
                }
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    // MARK: - L1 标准分组 JSON

    private static let canonicalGroupedKeys: Set<String> = [
        "person_name", "phone", "email", "address", "id_number", "account", "money",
        "credential", "internal_host", "organization", "face_or_qr", "other",
        "spans", "columns", "keep",
    ]

    private struct GroupedParseResult {
        let envelope: ParsedDecisionEnvelope
        let recognizedCanonicalKey: Bool
        let malformed: Bool
    }

    private static func parseGroupedObject(_ dict: [String: Any]) -> ParsedDecisionEnvelope? {
        guard let parsed = parseGroupedObjectStrict(dict) else { return nil }
        return parsed.envelope
    }

    private static func parseGroupedObjectStrict(_ dict: [String: Any]) -> GroupedParseResult? {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var spanHits: [ParsedSpanDecision] = []
        var columnHits: [ParsedDecisionEnvelope.ColumnHit] = []
        var keepSlotIDs: [Int] = []
        var recognizedCanonicalKey = false
        var recognizedAnyKey = false
        var malformed = false

        for (rawKey, rawValue) in dict {
            let lowerKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if canonicalGroupedKeys.contains(lowerKey) {
                recognizedCanonicalKey = true
            }

            if lowerKey == "keep" || lowerKey == "保留" {
                recognizedAnyKey = true
                if let values = extractIntListStrict(from: rawValue) {
                    keepSlotIDs.append(contentsOf: values)
                } else {
                    malformed = true
                }
                continue
            }

            if lowerKey == "columns" || lowerKey == "列" {
                recognizedAnyKey = true
                guard let arr = rawValue as? [Any] else {
                    malformed = true
                    continue
                }
                for item in arr {
                    if let str = item as? String, !str.trimmingCharacters(in: .whitespaces).isEmpty {
                        columnHits.append(.init(handle: normalizeColumnHandle(str)))
                    } else if let obj = item as? [String: Any],
                              let handleStr = (obj["column"] ?? obj["id"] ?? obj["handle"]) as? String,
                              !handleStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        let category: SensitiveCategory?
                        if let rawCategory = (obj["type"] ?? obj["category"]) as? String {
                            category = mapCategory(rawCategory)
                            if category == nil { malformed = true }
                        } else {
                            category = nil
                        }
                        columnHits.append(.init(handle: normalizeColumnHandle(handleStr), category: category))
                    } else {
                        malformed = true
                    }
                }
                continue
            }

            if lowerKey == "spans" || lowerKey == "片段" || lowerKey == "findings" || lowerKey == "items" {
                recognizedAnyKey = true
                guard let arr = rawValue as? [Any] else {
                    malformed = true
                    continue
                }
                for item in arr {
                    guard let obj = item as? [String: Any] else {
                        malformed = true
                        continue
                    }
                    let idValue = obj["id"] ?? obj["slot"] ?? obj["slot_id"]
                    let id = extractInt(from: idValue)
                    if idValue != nil && id == nil { malformed = true }
                    let rawCategory = (obj["type"] ?? obj["category"] ?? obj["label"]) as? String
                    let category = rawCategory.flatMap(mapCategory) ?? .custom
                    let rawText = (obj["text"] ?? obj["exactText"] ?? obj["value"]) as? String
                    if let text = rawText,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        spanHits.append(ParsedSpanDecision(slotID: id, text: text, category: category))
                    } else if let id, rawText == nil {
                        slotHits.append(.init(slotID: id, category: category))
                    } else {
                        malformed = true
                    }
                }
                continue
            }

            if let category = mapCategory(rawKey) {
                recognizedAnyKey = true
                guard let values = extractIntListStrict(from: rawValue) else {
                    malformed = true
                    continue
                }
                for id in values {
                    slotHits.append(.init(slotID: id, category: category))
                }
                // 兼容模型在类别数组里直接塞入原文；原文字符串保持 L2 候选，不再被静默丢弃。
                if let arr = rawValue as? [Any] {
                    for item in arr {
                        if let str = item as? String, extractInt(from: str) == nil {
                            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                spanHits.append(ParsedSpanDecision(slotID: nil, text: trimmed, category: category))
                            }
                        }
                    }
                }
            }
        }

        // 空 JSON 对象 `{}` 是合法的“无敏感项”L1 响应；已知键的畸形值则必须明确失败。
        if dict.isEmpty {
            return GroupedParseResult(
                envelope: ParsedDecisionEnvelope(parsedLayer: 1, parseStatus: .noFindings),
                recognizedCanonicalKey: true,
                malformed: false
            )
        }
        guard recognizedAnyKey else { return nil }
        let layer = recognizedCanonicalKey ? 1 : 2
        if malformed {
            return GroupedParseResult(
                envelope: ParsedDecisionEnvelope(
                    slotHits: deduplicateSlotHits(slotHits),
                    spanHits: spanHits,
                    columnHits: columnHits,
                    keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
                    parsedLayer: layer,
                    parseStatus: .invalid("决策 JSON 包含非法类型或空片段"),
                    discardedEntryCount: 1
                ),
                recognizedCanonicalKey: recognizedCanonicalKey,
                malformed: true
            )
        }
        let hasFindings = !slotHits.isEmpty || !spanHits.isEmpty || !columnHits.isEmpty || !keepSlotIDs.isEmpty
        return GroupedParseResult(
            envelope: ParsedDecisionEnvelope(
                slotHits: deduplicateSlotHits(slotHits),
                spanHits: spanHits,
                columnHits: columnHits,
                keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
                parsedLayer: layer,
                parseStatus: hasFindings ? .complete : .noFindings
            ),
            recognizedCanonicalKey: recognizedCanonicalKey,
            malformed: false
        )
    }

    // MARK: - L2 形态兼容（id->category 字典 / 逐条对象数组 / 宽松文本）

    private static func parseCompatibleDictionary(_ dict: [String: Any]) -> ParsedDecisionEnvelope? {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var keepSlotIDs: [Int] = []
        var malformed = false
        var recognizedIDKey = false

        for (rawKey, rawValue) in dict {
            guard let id = extractInt(from: rawKey) else { continue }
            recognizedIDKey = true
            guard let str = rawValue as? String else {
                malformed = true
                continue
            }
            let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "keep" || lower == "保留" {
                keepSlotIDs.append(id)
            } else if let cat = mapCategory(str) {
                slotHits.append(.init(slotID: id, category: cat))
            } else {
                malformed = true
            }
        }

        guard recognizedIDKey else { return nil }
        let hasFindings = !slotHits.isEmpty || !keepSlotIDs.isEmpty
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: 2,
            parseStatus: malformed
                ? .invalid("兼容决策字典包含无法识别的值")
                : (hasFindings ? .complete : .noFindings)
        )
    }

    private static func parseCompatibleArray(_ array: [Any]) -> ParsedDecisionEnvelope? {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var spanHits: [ParsedSpanDecision] = []
        var keepSlotIDs: [Int] = []
        var malformed = false

        for item in array {
            if let obj = item as? [String: Any] {
                let id = extractInt(from: obj["id"] ?? obj["slot"] ?? obj["node"])
                let actionStr = (obj["action"] as? String)?.lowercased()
                if actionStr == "keep" {
                    if let id {
                        keepSlotIDs.append(id)
                    } else {
                        malformed = true
                    }
                    continue
                }
                let catStr = (obj["type"] ?? obj["category"] ?? obj["label"]) as? String ?? "other"
                let category = mapCategory(catStr) ?? .custom
                if let text = (obj["text"] ?? obj["exactText"]) as? String,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    spanHits.append(ParsedSpanDecision(slotID: id, text: text, category: category))
                } else if let id {
                    slotHits.append(.init(slotID: id, category: category))
                } else {
                    malformed = true
                }
            } else if let str = item as? String {
                parseLooseToken(str, slotHits: &slotHits, keepSlotIDs: &keepSlotIDs, malformed: &malformed)
            } else {
                malformed = true
            }
        }

        let hasFindings = !slotHits.isEmpty || !spanHits.isEmpty || !keepSlotIDs.isEmpty
        if !hasFindings && !malformed { return nil }
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            spanHits: spanHits,
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: 2,
            parseStatus: malformed
                ? .invalid("兼容决策数组包含无法识别的条目")
                : (hasFindings ? .complete : .noFindings)
        )
    }

    private static func parseLooseTextFallback(_ text: String) -> ParsedDecisionEnvelope {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var keepSlotIDs: [Int] = []
        var malformed = false

        let parts = text.components(separatedBy: CharacterSet(charactersIn: ",\n;，；"))
        for part in parts where !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parseLooseToken(part, slotHits: &slotHits, keepSlotIDs: &keepSlotIDs, malformed: &malformed)
        }

        let hasFindings = !slotHits.isEmpty || !keepSlotIDs.isEmpty
        if !hasFindings && !malformed {
            return ParsedDecisionEnvelope(
                parsedLayer: 0,
                parseStatus: .invalid("模型输出不是可用的决策 JSON")
            )
        }
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: 2,
            parseStatus: malformed
                ? .invalid("模型输出包含无法识别的决策片段")
                : (hasFindings ? .complete : .noFindings),
            discardedEntryCount: malformed ? 1 : 0
        )
    }

    private static func parseLooseToken(
        _ raw: String,
        slotHits: inout [ParsedDecisionEnvelope.SlotHit],
        keepSlotIDs: inout [Int],
        malformed: inout Bool
    ) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 只在整段就是明确决策 token（可选 keep 前缀 + #/N 编号 + 已知类别）时接受，
        // 避免把模型解释文字中的普通数字误识别为槽位号。
        let pattern = #"^(?:(keep|保留)\s*[:：-]?\s*)?(?:#|N|n)?(\d{1,9})(?:\s*[:：-]?\s*(.+))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: trimmed, options: [], range: NSRange(trimmed.startIndex ..< trimmed.endIndex, in: trimmed)),
              let idRange = Range(match.range(at: 2), in: trimmed),
              let id = Int(trimmed[idRange])
        else {
            malformed = true
            return
        }

        let keepMarker = Range(match.range(at: 1), in: trimmed).map { String(trimmed[$0]).lowercased() }
        if keepMarker != nil || trimmed.hasPrefix("-") {
            keepSlotIDs.append(id)
            return
        }
        guard let categoryRange = Range(match.range(at: 3), in: trimmed) else {
            malformed = true
            return
        }
        let categoryRaw = String(trimmed[categoryRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let category = mapCategory(categoryRaw) else {
            malformed = true
            return
        }
        slotHits.append(.init(slotID: id, category: category, confidence: 0.90))
    }

    // MARK: - 数值提取辅助与响应完整性核对

    private static func extractInt(from value: Any?) -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let bool = value as? NSNumber, CFGetTypeID(bool) == CFBooleanGetTypeID() {
            return nil
        }
        if let intVal = value as? Int { return intVal }
        if let num = value as? NSNumber {
            let doubleValue = num.doubleValue
            guard doubleValue.isFinite, doubleValue.rounded() == doubleValue,
                  doubleValue >= 0, doubleValue <= Double(Int.max)
            else {
                return nil
            }
            return num.intValue
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "#[]")))
            if let parsed = Int(trimmed) { return parsed >= 0 ? parsed : nil }
            if trimmed.hasPrefix("N") || trimmed.hasPrefix("n"), let parsed = Int(trimmed.dropFirst()) {
                return parsed >= 0 ? parsed : nil
            }
        }
        return nil
    }

    private static func extractIntListStrict(from value: Any) -> [Int]? {
        if let arr = value as? [Any] {
            var result: [Int] = []
            for item in arr {
                guard let id = extractInt(from: item) else { return nil }
                result.append(id)
            }
            return result
        }
        guard let single = extractInt(from: value) else { return nil }
        return [single]
    }

    /// 将 Decisions API 的原始答案与本次发送的问题 ID 对齐。缺项/重复/未知/非法答案全部拒绝，
    /// 合法空答案只对应“全部明确 keep”，不能与空响应混淆。
    static func reconcileProjectionAnswers(
        _ items: [ParsedRawDecisionItem],
        projection: AIProjection,
        expectedIDs: [Int]? = nil
    ) -> (hits: [ParsedDecisionEnvelope.SlotHit], keep: [Int], status: DecisionParseStatus) {
        // 实际执行路径传入 expectedIDs；静态解析未传时仍按整份投影校验，避免缺项被当作无命中。
        let expected = expectedIDs.map(Set.init) ?? Set(projection.slotsByID.keys).union(
            projection.rawFallbackLineIndices.map { AIInputCompletenessValidator.rawLineID(for: $0) }
        )
        var seen: Set<Int> = []
        var duplicateIDs: Set<Int> = []
        var hits: [ParsedDecisionEnvelope.SlotHit] = []
        var keep: [Int] = []

        for item in items {
            let trimmedID = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let numericStr = (trimmedID.hasPrefix("S") || trimmedID.hasPrefix("s"))
                ? String(trimmedID.dropFirst())
                : trimmedID
            guard let slotID = Int(numericStr), slotID >= 0 else {
                return (deduplicateSlotHits(hits), Array(Set(keep)).sorted(), .invalid("决策答案包含非法问题 ID：\(item.id)"))
            }
            guard expected.contains(slotID) else {
                return (deduplicateSlotHits(hits), Array(Set(keep)).sorted(), .invalid("决策答案引用了未发送的问题 ID：S\(slotID)"))
            }
            guard seen.insert(slotID).inserted else {
                duplicateIDs.insert(slotID)
                continue
            }

            let isRawLine = AIInputCompletenessValidator.lineIndex(forRawLineID: slotID)
                .map(projection.rawFallbackLineIndices.contains) == true
            guard projection.slotsByID[slotID] != nil || isRawLine else {
                return (deduplicateSlotHits(hits), Array(Set(keep)).sorted(), .invalid("决策答案引用了不存在的槽位 S\(slotID)"))
            }

            let outcome = OpenAIDecisionsEngine.interpretDecisionOutcome(item)
            switch outcome {
            case let .boolean(shouldRedact, confidence):
                if shouldRedact {
                    let category: SensitiveCategory = projection.slotsByID[slotID].map {
                        $0.visualKind == .barcode ? .barcode : .face
                    } ?? .custom
                    hits.append(.init(slotID: slotID, category: category, confidence: confidence))
                } else if (1.0 - confidence) < 0.25 {
                    keep.append(slotID)
                } else {
                    return (deduplicateSlotHits(hits), Array(Set(keep)).sorted(), .invalid("问题 S\(slotID) 的否定答案置信度不足"))
                }
            case let .keep(confidence):
                if (1.0 - confidence) <= 0.15 {
                    keep.append(slotID)
                } else {
                    return (deduplicateSlotHits(hits), Array(Set(keep)).sorted(), .invalid("问题 S\(slotID) 的 keep 置信度不足"))
                }
            case let .redact(category, confidence):
                hits.append(.init(slotID: slotID, category: category, confidence: confidence))
            case .unknown:
                return (deduplicateSlotHits(hits), Array(Set(keep)).sorted(), .invalid("问题 S\(slotID) 缺少可解释的决策答案"))
            }
        }

        let missing = expected.subtracting(seen).sorted()
        if !duplicateIDs.isEmpty {
            return (
                deduplicateSlotHits(hits),
                Array(Set(keep)).sorted(),
                .incomplete(expectedIDs: expected.sorted(), missingIDs: missing, duplicateIDs: duplicateIDs.sorted())
            )
        }
        if !missing.isEmpty {
            return (
                deduplicateSlotHits(hits),
                Array(Set(keep)).sorted(),
                .incomplete(expectedIDs: expected.sorted(), missingIDs: missing, duplicateIDs: [])
            )
        }
        return (
            deduplicateSlotHits(hits),
            Array(Set(keep)).sorted(),
            (hits.isEmpty && keep.isEmpty) ? .noFindings : .complete
        )
    }

    private static func normalizeColumnHandle(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()")))
            .lowercased()
        if let dotIdx = cleaned.lastIndex(of: ".") {
            return String(cleaned[cleaned.index(after: dotIdx)...])
        }
        return cleaned
    }

    private static func deduplicateSlotHits(_ hits: [ParsedDecisionEnvelope.SlotHit]) -> [ParsedDecisionEnvelope.SlotHit] {
        var bestBySlot: [Int: ParsedDecisionEnvelope.SlotHit] = [:]
        for hit in hits {
            if let existing = bestBySlot[hit.slotID] {
                if hit.category.sensitivityLevel > existing.category.sensitivityLevel
                    || (hit.category.sensitivityLevel == existing.category.sensitivityLevel && hit.confidence > existing.confidence)
                {
                    bestBySlot[hit.slotID] = hit
                }
            } else {
                bestBySlot[hit.slotID] = hit
            }
        }
        return bestBySlot.values.sorted { $0.slotID < $1.slotID }
    }
}
