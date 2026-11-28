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

    public init(
        slotHits: [SlotHit] = [],
        spanHits: [ParsedSpanDecision] = [],
        columnHits: [ColumnHit] = [],
        keepSlotIDs: [Int] = [],
        parsedLayer: Int = 0
    ) {
        self.slotHits = slotHits
        self.spanHits = spanHits
        self.columnHits = columnHits
        self.keepSlotIDs = keepSlotIDs
        self.parsedLayer = parsedLayer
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
        return parseLooseTextFallback(cleaned)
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

    private static func parseGroupedObject(_ dict: [String: Any]) -> ParsedDecisionEnvelope? {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var spanHits: [ParsedSpanDecision] = []
        var columnHits: [ParsedDecisionEnvelope.ColumnHit] = []
        var keepSlotIDs: [Int] = []
        var recognizedCanonicalKey = false
        var recognizedAnyKey = false

        for (rawKey, rawValue) in dict {
            let lowerKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if canonicalGroupedKeys.contains(lowerKey) {
                recognizedCanonicalKey = true
            }

            if lowerKey == "keep" || lowerKey == "保留" {
                recognizedAnyKey = true
                keepSlotIDs.append(contentsOf: extractIntList(from: rawValue))
                continue
            }

            if lowerKey == "columns" || lowerKey == "列" {
                recognizedAnyKey = true
                if let arr = rawValue as? [Any] {
                    for item in arr {
                        if let str = item as? String, !str.trimmingCharacters(in: .whitespaces).isEmpty {
                            columnHits.append(.init(handle: normalizeColumnHandle(str)))
                        } else if let obj = item as? [String: Any],
                                  let handleStr = (obj["column"] ?? obj["id"] ?? obj["handle"]) as? String
                        {
                            let cat = ((obj["type"] ?? obj["category"]) as? String).flatMap(mapCategory)
                            columnHits.append(.init(handle: normalizeColumnHandle(handleStr), category: cat))
                        }
                    }
                }
                continue
            }

            if lowerKey == "spans" || lowerKey == "片段" || lowerKey == "findings" || lowerKey == "items" {
                recognizedAnyKey = true
                if let arr = rawValue as? [Any] {
                    for item in arr {
                        if let obj = item as? [String: Any] {
                            let id = extractInt(from: obj["id"] ?? obj["slot"] ?? obj["slot_id"])
                            let catStr = (obj["type"] ?? obj["category"] ?? obj["label"]) as? String ?? "other"
                            let category = mapCategory(catStr) ?? .custom
                            if let text = (obj["text"] ?? obj["exactText"] ?? obj["value"]) as? String,
                               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            {
                                spanHits.append(ParsedSpanDecision(slotID: id, text: text, category: category))
                            } else if let id {
                                slotHits.append(.init(slotID: id, category: category))
                            }
                        }
                    }
                }
                continue
            }

            if let category = mapCategory(rawKey) {
                recognizedAnyKey = true
                let ids = extractIntList(from: rawValue)
                for id in ids {
                    slotHits.append(.init(slotID: id, category: category))
                }
                // 兼容某些模型在类别数组里直接塞了字符串原文（如 {"person_name": ["张三"]}）。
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

        // 空 JSON 对象 `{}` 是合法的「无敏感项」L1 响应。
        if dict.isEmpty {
            return ParsedDecisionEnvelope(parsedLayer: 1)
        }
        guard recognizedAnyKey else { return nil }
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            spanHits: spanHits,
            columnHits: columnHits,
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: recognizedCanonicalKey ? 1 : 2
        )
    }

    // MARK: - L2 形态兼容（id->category 字典 / 逐条对象数组 / 宽松文本）

    private static func parseCompatibleDictionary(_ dict: [String: Any]) -> ParsedDecisionEnvelope? {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var keepSlotIDs: [Int] = []

        for (rawKey, rawValue) in dict {
            guard let id = extractInt(from: rawKey) else { continue }
            if let str = rawValue as? String {
                let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower == "keep" || lower == "保留" {
                    keepSlotIDs.append(id)
                } else if let cat = mapCategory(str) {
                    slotHits.append(.init(slotID: id, category: cat))
                }
            }
        }

        guard !slotHits.isEmpty || !keepSlotIDs.isEmpty else { return nil }
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: 2
        )
    }

    private static func parseCompatibleArray(_ array: [Any]) -> ParsedDecisionEnvelope? {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var spanHits: [ParsedSpanDecision] = []
        var keepSlotIDs: [Int] = []

        for item in array {
            if let obj = item as? [String: Any] {
                let id = extractInt(from: obj["id"] ?? obj["slot"] ?? obj["node"])
                let actionStr = (obj["action"] as? String)?.lowercased()
                if actionStr == "keep", let id {
                    keepSlotIDs.append(id)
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
                }
            } else if let str = item as? String {
                parseLooseToken(str, slotHits: &slotHits, keepSlotIDs: &keepSlotIDs)
            }
        }

        guard !slotHits.isEmpty || !spanHits.isEmpty || !keepSlotIDs.isEmpty else { return nil }
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            spanHits: spanHits,
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: 2
        )
    }

    private static func parseLooseTextFallback(_ text: String) -> ParsedDecisionEnvelope {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var keepSlotIDs: [Int] = []

        let parts = text.components(separatedBy: CharacterSet(charactersIn: ",\n;，；"))
        for part in parts {
            parseLooseToken(part, slotHits: &slotHits, keepSlotIDs: &keepSlotIDs)
        }

        let layer = (!slotHits.isEmpty || !keepSlotIDs.isEmpty) ? 2 : 0
        return ParsedDecisionEnvelope(
            slotHits: deduplicateSlotHits(slotHits),
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: layer
        )
    }

    private static func parseLooseToken(
        _ raw: String,
        slotHits: inout [ParsedDecisionEnvelope.SlotHit],
        keepSlotIDs: inout [Int]
    ) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let idRegex = try? NSRegularExpression(pattern: #"(?:#|\[#|N)?(\d{1,4})\]?"#, options: []),
              let match = idRegex.firstMatch(in: trimmed, options: [], range: NSRange(trimmed.startIndex ..< trimmed.endIndex, in: trimmed)),
              let idRange = Range(match.range(at: 1), in: trimmed),
              let id = Int(trimmed[idRange])
        else {
            return
        }

        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("-") || lower.contains("keep") || trimmed.contains("保留") {
            keepSlotIDs.append(id)
            return
        }

        let remainder = trimmed
            .replacingOccurrences(of: String(trimmed[Range(match.range, in: trimmed)!]), with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：()（）-")))
        let category = mapCategory(remainder) ?? .custom
        slotHits.append(.init(slotID: id, category: category, confidence: mapCategory(remainder) != nil ? 0.90 : 0.60))
    }

    // MARK: - 数值提取辅助

    private static func extractInt(from value: Any?) -> Int? {
        if let intVal = value as? Int { return intVal }
        if let num = value as? NSNumber { return num.intValue }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "#[]")))
            if let parsed = Int(trimmed) { return parsed }
            if trimmed.hasPrefix("N") || trimmed.hasPrefix("n"), let parsed = Int(trimmed.dropFirst()) {
                return parsed
            }
        }
        return nil
    }

    private static func extractIntList(from value: Any) -> [Int] {
        if let arr = value as? [Any] {
            return arr.compactMap(extractInt(from:))
        }
        if let single = extractInt(from: value) {
            return [single]
        }
        return []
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
