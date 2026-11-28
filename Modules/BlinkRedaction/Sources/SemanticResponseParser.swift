import Foundation
import BlinkCore

/// 语义模型原始文本解析错误（供 OpenAI 兼容引擎与 MLX 引擎共享）。
public enum SemanticResponseParseError: LocalizedError, Sendable, Equatable {
    case emptyResponse
    case noJSONPayloadFound
    case invalidJSONStructure(String)

    public var errorDescription: String? {
        switch self {
        case .emptyResponse:
            return "model returned empty response"
        case .noJSONPayloadFound:
            return "no json payload found in model output"
        case let .invalidJSONStructure(detail):
            return "failed to decode semantic findings json: \(detail)"
        }
    }
}

/// 面向非 `@Generable` 语义后端（OpenAI 兼容 API、内嵌 MLX 模型）的容错结构化 JSON 解析器。
/// 支持自动剥离 `<think>...</think>` 思考块、Markdown 代码块包裹、外围解释性文字，
/// 并兼容 `{"findings": [...]}` 对象与裸 JSON 数组 `[...]` 两种返回形态。
public enum SemanticResponseParser {
    /// 追加给非 `@Generable` 模型的紧凑 JSON 输出格式指令。
    public static let jsonOutputFormatInstruction = """
    仅输出合法 JSON，勿加说明：
    {"findings":[{"lineIndex":0,"exactText":"原文","category":"personName","reason":"人名"}]}
    category 限：personName|address|phone|email|idNumber|financial|credential|internalHost|organization|custom；reason ≤8字；无命中返回 {"findings":[]}。
    """

    /// 将模型生成的原始字符串解析为 `[SemanticFinding]`。
    public static func parse(_ rawText: String) throws -> [SemanticFinding] {
        let strippedThinking = stripThinkingBlocks(from: rawText)
        let cleaned = strippedThinking.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw SemanticResponseParseError.emptyResponse
        }

        let candidates = extractJSONCandidates(from: cleaned)
        guard !candidates.isEmpty else {
            throw SemanticResponseParseError.noJSONPayloadFound
        }

        var lastError: String = "unknown json error"
        for candidate in candidates {
            guard let data = candidate.data(using: .utf8) else { continue }
            do {
                return try decodeFindings(from: data)
            } catch {
                lastError = error.localizedDescription
            }
        }

        throw SemanticResponseParseError.invalidJSONStructure(lastError)
    }

    // MARK: - 内部清洗与提取

    /// 剥离 Qwen3 / DeepSeek 等推理模型可能输出的 `<think>...</think>` 思考过程。
    static func stripThinkingBlocks(from text: String) -> String {
        var result = text
        while let startRange = result.range(of: "<think>", options: .caseInsensitive) {
            if let endRange = result.range(
                of: "</think>",
                options: .caseInsensitive,
                range: startRange.upperBound ..< result.endIndex
            ) {
                result.removeSubrange(startRange.lowerBound ..< endRange.upperBound)
            } else {
                // 未闭合的思考标签：保留标签之前的内容（若之前为空则截取后半段尝试恢复）。
                let before = String(result[..<startRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                result = before.isEmpty ? String(result[startRange.upperBound...]) : before
                break
            }
        }
        return result
    }

    private static func extractJSONCandidates(from text: String) -> [String] {
        var candidates: [String] = []

        // 1. 提取全部 Markdown ```json ... ``` 或 ``` ... ``` 代码块内容。
        let fenceBlocks = extractMarkdownCodeBlocks(from: text)
        for block in fenceBlocks {
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                candidates.append(trimmed)
                if let balanced = extractOutermostBalancedJSON(from: trimmed), balanced != trimmed {
                    candidates.append(balanced)
                }
            }
        }

        // 2. 尝试原文与最外层平衡 JSON 片段。
        candidates.append(text)
        if let balanced = extractOutermostBalancedJSON(from: text), balanced != text {
            candidates.append(balanced)
        }

        // 去重保持顺序。
        var seen: Set<String> = []
        return candidates.filter { seen.insert($0).inserted }
    }

    private static func extractMarkdownCodeBlocks(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"```(?:json|JSON)?\s*\n?([\s\S]*?)```"#,
            options: []
        ) else {
            return []
        }
        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: nsRange).compactMap { match in
            guard match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: text)
            else {
                return nil
            }
            return String(text[range])
        }
    }

    /// 扫描提取第一个完整平衡的 `{ ... }` 或 `[ ... ]` 子串（正确跳过字符串字面量与转义引号）。
    private static func extractOutermostBalancedJSON(from text: String) -> String? {
        guard let openIndex = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else {
            return nil
        }
        let openChar = text[openIndex]
        let closeChar: Character = (openChar == "{") ? "}" : "]"

        var depth = 0
        var inString = false
        var isEscaped = false
        var cursor = openIndex

        while cursor < text.endIndex {
            let ch = text[cursor]
            if inString {
                if isEscaped {
                    isEscaped = false
                } else if ch == "\\" {
                    isEscaped = true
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
                        let endIndex = text.index(after: cursor)
                        return String(text[openIndex ..< endIndex])
                    }
                }
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    // MARK: - 宽容解码

    private struct RawEnvelope: Decodable {
        let findings: [RawFinding]
    }

    private struct RawFinding: Decodable {
        let lineIndex: Int
        let exactText: String
        let category: String?
        let reason: String?

        private enum CodingKeys: String, CodingKey {
            case lineIndex
            case line_index
            case exactText
            case exact_text
            case text
            case category
            case reason
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            if let idx = try? container.decode(Int.self, forKey: .lineIndex) {
                lineIndex = idx
            } else if let idxStr = try? container.decode(String.self, forKey: .lineIndex), let parsed = Int(idxStr.trimmingCharacters(in: .whitespaces)) {
                lineIndex = parsed
            } else if let idx = try? container.decode(Int.self, forKey: .line_index) {
                lineIndex = idx
            } else if let idxStr = try? container.decode(String.self, forKey: .line_index), let parsed = Int(idxStr.trimmingCharacters(in: .whitespaces)) {
                lineIndex = parsed
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.lineIndex,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "missing lineIndex")
                )
            }

            if let text = try? container.decode(String.self, forKey: .exactText) {
                exactText = text
            } else if let text = try? container.decode(String.self, forKey: .exact_text) {
                exactText = text
            } else if let text = try? container.decode(String.self, forKey: .text) {
                exactText = text
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.exactText,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "missing exactText")
                )
            }

            category = try? container.decodeIfPresent(String.self, forKey: .category)
            reason = try? container.decodeIfPresent(String.self, forKey: .reason)
        }
    }

    private static func decodeFindings(from data: Data) throws -> [SemanticFinding] {
        let decoder = JSONDecoder()
        let rawList: [RawFinding]
        if let envelope = try? decoder.decode(RawEnvelope.self, from: data) {
            rawList = envelope.findings
        } else {
            rawList = try decoder.decode([RawFinding].self, from: data)
        }

        return rawList.compactMap { item in
            let trimmedText = item.exactText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { return nil }
            let resolvedReason = (item.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return SemanticFinding(
                lineIndex: item.lineIndex,
                exactText: trimmedText,
                category: mapCategory(item.category),
                reason: resolvedReason.isEmpty ? "AI 语义识别" : resolvedReason
            )
        }
    }

    private static func mapCategory(_ raw: String?) -> SensitiveCategory {
        guard let raw else { return .custom }
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")

        switch normalized {
        case "personname", "person", "name":
            return .personName
        case "address", "location", "place":
            return .address
        case "phone", "phonenumber", "mobile":
            return .phone
        case "email", "emailaddress":
            return .email
        case "idnumber", "idcard", "identity", "ssn":
            return .idNumber
        case "financial", "finance", "bankcard", "payment", "amount":
            return .financial
        case "credential", "secret", "apikey", "token", "password":
            return .credential
        case "internalhost", "host", "ip", "ipaddress", "domain":
            return .internalHost
        case "organization", "org", "company":
            return .organization
        default:
            return .custom
        }
    }
}
