import Foundation
import BlinkCore
import Network
import OSLog

// MARK: - 规则匹配模型

/// 单行内的字符范围命中片段。
public struct LineSpan: Sendable, Hashable {
    public let lineIndex: Int
    public let range: Range<String.Index>

    public init(lineIndex: Int, range: Range<String.Index>) {
        self.lineIndex = lineIndex
        self.range = range
    }
}

/// 规则引擎单条命中结果（支持单行命中与跨行拼接 Token 的双行片段命中）。
public struct RuleMatch: Sendable, Hashable {
    public let ruleID: String
    public let category: SensitiveCategory
    public let source: DetectionSource
    public let style: RedactionStyle
    public let reason: String
    public let isEnabled: Bool
    /// 命中的行与字符范围列表（常规规则为 1 项，跨行断开长 Token 为相邻 2 项）。
    public let spans: [LineSpan]
    /// 命中的原文文本，用于调试与占位追踪。
    public let matchedText: String

    public init(
        ruleID: String,
        category: SensitiveCategory,
        source: DetectionSource,
        style: RedactionStyle,
        reason: String,
        isEnabled: Bool,
        spans: [LineSpan],
        matchedText: String
    ) {
        self.ruleID = ruleID
        self.category = category
        self.source = source
        self.style = style
        self.reason = reason
        self.isEnabled = isEnabled
        self.spans = spans
        self.matchedText = matchedText
    }
}

/// 无效自定义正则的诊断信息。
public struct InvalidCustomRegex: Sendable, Hashable {
    public let pattern: String
    public let errorDescription: String

    public init(pattern: String, errorDescription: String) {
        self.pattern = pattern
        self.errorDescription = errorDescription
    }
}

/// 规则引擎执行汇总。
public struct RuleEngineResult: Sendable, Hashable {
    public let matches: [RuleMatch]
    public let invalidCustomRegexes: [InvalidCustomRegex]

    public init(matches: [RuleMatch], invalidCustomRegexes: [InvalidCustomRegex] = []) {
        self.matches = matches
        self.invalidCustomRegexes = invalidCustomRegexes
    }
}

// MARK: - 纯函数校验器（可直接单测）

/// 结构化敏感信息校验器集合，用于降低正则误报率。
public enum RedactionValidators {
    /// 中国大陆有效省级行政区划前两位代码（GB/T 2260）。
    private static let validChinaProvinceCodes: Set<String> = [
        "11", "12", "13", "14", "15",
        "21", "22", "23",
        "31", "32", "33", "34", "35", "36", "37",
        "41", "42", "43", "44", "45", "46",
        "50", "51", "52", "53", "54",
        "61", "62", "63", "64", "65",
        "71", "81", "82",
    ]

    /// 常见版本号前置词，用于排除 `version 1.2.3.4` 等非 IP 场景。
    private static let versionContextKeywords: Set<String> = [
        "v", "ver", "version", "release", "rel", "build", "sdk",
        "macos", "ios", "swift", "xcode", "app", "tag", "rev",
    ]

    /// 校验 18 位中国居民身份证号（行政区划前缀 + 合法出生日期 + GB 11643-1999 校验码）。
    public static func isValidChineseIDCard(_ candidate: String) -> Bool {
        let chars = Array(candidate.uppercased())
        guard chars.count == 18 else { return false }

        let province = String(chars[0 ..< 2])
        guard validChinaProvinceCodes.contains(province) else { return false }

        // 前 17 位必须全部为 ASCII 数字。
        var digits: [Int] = []
        digits.reserveCapacity(17)
        for idx in 0 ..< 17 {
            guard let ascii = chars[idx].asciiValue, ascii >= 48, ascii <= 57 else {
                return false
            }
            digits.append(Int(ascii - 48))
        }

        // 校验出生日期 YYYYMMDD 合法性（含闰年判断）。
        guard let year = Int(String(chars[6 ..< 10])),
              let month = Int(String(chars[10 ..< 12])),
              let day = Int(String(chars[12 ..< 14])),
              (1900 ... 2099).contains(year),
              (1 ... 12).contains(month),
              day >= 1,
              day <= daysInMonth(year: year, month: month)
        else {
            return false
        }

        // GB 11643-1999 加权因子与余数映射表。
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkChars: [Character] = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]

        var weightedSum = 0
        for idx in 0 ..< 17 {
            weightedSum += digits[idx] * weights[idx]
        }
        return chars[17] == checkChars[weightedSum % 11]
    }

    /// 校验银行卡号（提取数字后长度 13–19 位且满足 Luhn 算法，排除全零串）。
    public static func isValidBankCard(_ candidate: String) -> Bool {
        let digits = candidate.compactMap { ch -> Int? in
            guard let ascii = ch.asciiValue, ascii >= 48, ascii <= 57 else { return nil }
            return Int(ascii - 48)
        }
        guard (13 ... 19).contains(digits.count) else { return false }
        guard digits.contains(where: { $0 != 0 }) else { return false }

        var sum = 0
        var shouldDouble = false
        for digit in digits.reversed() {
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 {
                    value -= 9
                }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }

    /// 校验中国大陆 11 位手机号或带 `+` 区号的国际手机号。
    public static func isValidPhone(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }

        let compact = trimmed.replacingOccurrences(of: #"[\s\-()]"#, with: "", options: .regularExpression)
        if compact.hasPrefix("+") {
            let digitsOnly = String(compact.dropFirst())
            guard digitsOnly.allSatisfy(\.isASCII), digitsOnly.allSatisfy(\.isNumber) else {
                return false
            }
            if digitsOnly.hasPrefix("86") {
                let national = String(digitsOnly.dropFirst(2))
                return isMainlandChinaMobile(national)
            }
            // E.164 国际号：国家码不能为 0，总位数 8–15 位。
            guard let first = digitsOnly.first, first != "0" else { return false }
            return (8 ... 15).contains(digitsOnly.count)
        }

        if compact.hasPrefix("86"), compact.count == 13 {
            return isMainlandChinaMobile(String(compact.dropFirst(2)))
        }
        return isMainlandChinaMobile(compact)
    }

    private static func isMainlandChinaMobile(_ digits: String) -> Bool {
        guard digits.count == 11,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let first = digits.first, first == "1"
        else {
            return false
        }
        let second = digits[digits.index(after: digits.startIndex)]
        return ("3" ... "9").contains(second)
    }

    /// 校验邮箱格式与合法顶级域。
    public static func isValidEmail(_ candidate: String) -> Bool {
        let parts = candidate.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }

        let local = String(parts[0])
        let domain = String(parts[1])
        guard !local.isEmpty, local.count <= 64,
              !domain.isEmpty, domain.count <= 253,
              !local.hasPrefix("."), !local.hasSuffix("."), !local.contains(".."),
              !domain.hasPrefix("."), !domain.hasSuffix("."), !domain.contains("..")
        else {
            return false
        }

        let labels = domain.split(separator: ".")
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-")
            else {
                return false
            }
        }

        guard let tld = labels.last else { return false }
        guard (2 ... 24).contains(tld.count),
              tld.allSatisfy({ $0.isASCII && $0.isLetter })
        else {
            return false
        }
        return true
    }

    /// 校验 IPv4 或 IPv6 地址，并基于上下文排除版本号形态（如 `v1.2.3.4`、`version 1.2.3.4`、`1.2.3.4-beta`）。
    public static func isValidIPAddress(
        _ candidate: String,
        in line: String,
        matchRange: Range<String.Index>
    ) -> Bool {
        // 排除紧贴相邻数字或点号的分段（如 1.2.3.4.5）。
        if matchRange.lowerBound > line.startIndex {
            let prev = line[line.index(before: matchRange.lowerBound)]
            if prev.isNumber || prev == "." {
                return false
            }
        }
        if matchRange.upperBound < line.endIndex {
            let next = line[matchRange.upperBound]
            if next.isNumber || next == "." {
                return false
            }
        }

        if candidate.contains(":") {
            guard candidate.filter({ $0 == ":" }).count >= 2 else { return false }
            return IPv6Address(candidate) != nil
        }

        guard IPv4Address(candidate) != nil else {
            return false
        }

        // 检查紧邻前缀是否为 `v` / `V`（例如 `v1.2.3.4`）。
        if matchRange.lowerBound > line.startIndex {
            let prevIndex = line.index(before: matchRange.lowerBound)
            let prevChar = line[prevIndex]
            if prevChar == "v" || prevChar == "V" {
                let beforeVIsBoundary: Bool
                if prevIndex == line.startIndex {
                    beforeVIsBoundary = true
                } else {
                    let beforeV = line[line.index(before: prevIndex)]
                    beforeVIsBoundary = !beforeV.isLetter && !beforeV.isNumber
                }
                if beforeVIsBoundary {
                    return false
                }
            }
        }

        // 检查前导语义词（例如 `version 1.2.3.4`、`version: 1.2.3.4`、`release=1.2.3.4`）。
        let prefixText = String(line[line.startIndex ..< matchRange.lowerBound])
        let trimmedPrefix = prefixText.trimmingCharacters(in: CharacterSet(charactersIn: " \t:=#"))
        if let lastWord = extractTrailingASCIIWord(from: trimmedPrefix),
           versionContextKeywords.contains(lastWord.lowercased())
        {
            return false
        }

        // 检查后续是否为预发布版本后缀（例如 `1.2.3.4-beta`、`1.2.3.4-rc1`）。
        let suffixText = String(line[matchRange.upperBound ..< line.endIndex]).lowercased()
        let preReleasePrefixes = ["-alpha", "-beta", "-rc", "-dev", "-snapshot", "+build"]
        if preReleasePrefixes.contains(where: { suffixText.hasPrefix($0) }) {
            return false
        }

        return true
    }

    /// 校验网卡 MAC 地址（要求分隔符一致，排除全零与全 F 广播地址）。
    public static func isValidMACAddress(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator: Character
        if trimmed.contains(":"), !trimmed.contains("-") {
            separator = ":"
        } else if trimmed.contains("-"), !trimmed.contains(":") {
            separator = "-"
        } else {
            return false
        }
        let parts = trimmed.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 6 else { return false }
        for part in parts {
            guard part.count == 2, part.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                return false
            }
        }
        let lower = trimmed.lowercased()
        if lower == "00:00:00:00:00:00" || lower == "00-00-00-00-00-00"
            || lower == "ff:ff:ff:ff:ff:ff" || lower == "ff-ff-ff-ff-ff-ff"
        {
            return false
        }
        return true
    }

    /// 校验 HTTP/HTTPS 网址（要求具备合法主机名且非空）。
    public static func isValidURL(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}'\""))
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false),
              !host.isEmpty
        else {
            return false
        }
        return host.contains(".") || host.lowercased() == "localhost"
    }

    /// 校验中国大陆固定电话（3 位或 4 位区号 + 连字符/空格 + 7–8 位号码）。
    public static func isValidChineseLandline(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: { $0 == "-" || $0 == " " })
        guard parts.count == 2 else { return false }
        let area = String(parts[0])
        let number = String(parts[1])
        guard area.allSatisfy({ $0.isASCII && $0.isNumber }),
              number.allSatisfy({ $0.isASCII && $0.isNumber }),
              area.hasPrefix("0"),
              (7 ... 8).contains(number.count)
        else {
            return false
        }
        if area.count == 3 {
            return area == "010" || area.hasPrefix("02")
        }
        if area.count == 4 {
            let second = area[area.index(after: area.startIndex)]
            return ("3" ... "9").contains(second)
        }
        return false
    }

    /// 校验中国大陆普通车牌（7 位）与新能源车牌（8 位），排除 `I`/`O` 并要求主体含至少 2 位数字。
    public static func isValidChineseLicensePlate(_ candidate: String) -> Bool {
        let compact = candidate.filter { !($0 == "·" || $0 == "•" || $0 == "-" || $0.isWhitespace) }
        let chars = Array(compact)
        guard chars.count == 7 || chars.count == 8 else { return false }
        let provinces: Set<Character> = Set("京津沪渝冀豫云辽黑湘皖鲁新苏浙赣鄂桂甘晋蒙陕吉闽贵粤青藏川宁琼")
        guard provinces.contains(chars[0]) else { return false }

        let cityChar = chars[1]
        guard cityChar.isASCII, cityChar.isUppercase, cityChar != "I", cityChar != "O" else {
            return false
        }
        let body = chars[2...]
        let digitCount = body.filter { $0.isASCII && $0.isNumber }.count
        guard digitCount >= 2 else { return false }

        if chars.count == 8 {
            // 新能源小型车（D/F 开头 + 1 位字母/数字 + 4 位数字）或大型车（5 位数字 + D/F 结尾）。
            let bodyChars = Array(body)
            let isSmallEV = (bodyChars[0] == "D" || bodyChars[0] == "F")
                && bodyChars[2 ... 5].allSatisfy({ $0.isASCII && $0.isNumber })
            let isLargeEV = (bodyChars[5] == "D" || bodyChars[5] == "F")
                && bodyChars[0 ... 4].allSatisfy({ $0.isASCII && $0.isNumber })
            return isSmallEV || isLargeEV
        }

        // 普通 7 位车牌：后 5 位不允许 I/O，末位允许特殊后缀字。
        let specialSuffix: Set<Character> = Set("挂学警港澳")
        for (idx, ch) in body.enumerated() {
            if idx == 4, specialSuffix.contains(ch) { continue }
            guard ch.isASCII, (ch.isNumber || (ch.isUppercase && ch != "I" && ch != "O")) else {
                return false
            }
        }
        return true
    }

    /// 计算字符串的香农熵（单位：bits/char）。
    public static func shannonEntropy(_ text: String) -> Double {
        guard !text.isEmpty else { return 0 }
        var frequencies: [Character: Int] = [:]
        var total = 0
        for ch in text {
            frequencies[ch, default: 0] += 1
            total += 1
        }
        let totalDouble = Double(total)
        var entropy = 0.0
        for count in frequencies.values {
            let probability = Double(count) / totalDouble
            entropy -= probability * log2(probability)
        }
        return entropy
    }

    /// 判断无已知前缀的长字符串是否属于高熵凭证/密钥。
    public static func isHighEntropyToken(_ candidate: String) -> Bool {
        guard candidate.count >= 20 else { return false }

        let lower = candidate.lowercased()
        // 排除 URL、邮箱与常见本地路径。
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") {
            return false
        }
        if candidate.contains("@") {
            return false
        }
        if candidate.filter({ $0 == "/" }).count >= 2, !candidate.hasSuffix("=") {
            return false
        }
        // 排除纯数字长串（如时间戳、订单号或已由银行卡/身份证规则处理的数字）。
        if candidate.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-" || $0 == "_") }) {
            return false
        }

        let hasLower = candidate.contains { $0.isASCII && $0.isLowercase }
        let hasUpper = candidate.contains { $0.isASCII && $0.isUppercase }
        let hasDigit = candidate.contains { $0.isASCII && $0.isNumber }
        let hasSymbol = candidate.contains { ch in
            ch == "_" || ch == "-" || ch == "+" || ch == "/" || ch == "=" || ch == "."
        }

        // 排除纯英文驼峰标识符（无数字）。
        guard hasDigit else { return false }

        let classCount = [hasLower, hasUpper, hasDigit, hasSymbol].filter(\.self).count
        let entropy = shannonEntropy(candidate)

        // 32 位以上十六进制摘要/密钥允许 2 类字符（十六进制字母 + 数字）且熵 ≥ 3.5。
        let isHex = candidate.allSatisfy { ch in
            ch.isASCII && (ch.isNumber || ("a" ... "f").contains(ch) || ("A" ... "F").contains(ch))
        }
        if isHex, candidate.count >= 32 {
            return entropy >= 3.5
        }

        return classCount >= 3 && entropy >= 3.8
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            return 31
        case 4, 6, 9, 11:
            return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default:
            return 0
        }
    }

    private static func extractTrailingASCIIWord(from text: String) -> String? {
        guard !text.isEmpty else { return nil }
        var index = text.endIndex
        while index > text.startIndex {
            let prev = text.index(before: index)
            let ch = text[prev]
            if ch.isASCII, ch.isLetter {
                index = prev
            } else {
                break
            }
        }
        guard index < text.endIndex else { return nil }
        return String(text[index ..< text.endIndex])
    }
}

// MARK: - 规则描述与引擎

/// 数据化规则描述，统一管理内置结构化规则的正则、校验器、敏感类别与样式。
struct RuleDescriptor: Sendable {
    let id: String
    let category: SensitiveCategory
    let reason: String
    let pattern: String
    let isEnabledInConfig: @Sendable (RedactionConfig) -> Bool
    let defaultEnabledState: @Sendable (RedactionConfig) -> Bool
    let validator: @Sendable (String, String, Range<String.Index>) -> Bool
}

/// 快速通道结构化文本规则引擎（内置规则 + 跨行长 Token 拼接二次匹配 + 自定义关键词/正则）。
public struct RuleRedactionEngine: Sendable {
    public init() {}

    /// 内置结构化规则清单（高敏优先，避免低敏规则误吞高敏片段）。
    private static let builtInRules: [RuleDescriptor] = [
        // 1. 已知前缀 API Key / Token / JWT / Bearer / 含凭证数据库连接串
        RuleDescriptor(
            id: "credential.known-prefix",
            category: .credential,
            reason: "疑似密钥或访问令牌",
            pattern: #"(?:sk-[A-Za-z0-9_\-]{16,}|gh[po]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[bp]-[A-Za-z0-9\-]{16,}|Bearer\s+[A-Za-z0-9._~+/=\-]{16,}|eyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}|(?:postgres(?:ql)?|mysql|redis|mongodb(?:\+srv)?|amqp)://[^:\s/]+:[^@\s/]+@[^\s]+)"#,
            isEnabledInConfig: { $0.detectCredentials },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in candidate.count >= 16 }
        ),
        // 2. 通用高熵串（`=` 仅允许作为 Base64 结尾填充，避免吞并 `KEY=VALUE` 左侧键名）
        RuleDescriptor(
            id: "credential.high-entropy",
            category: .credential,
            reason: "疑似高熵凭证密钥",
            pattern: #"(?<![A-Za-z0-9_+/\-\.])[A-Za-z0-9_+/\-\.]{18,}={0,2}(?![A-Za-z0-9_+/\-\.=])"#,
            isEnabledInConfig: { $0.detectCredentials },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isHighEntropyToken(candidate)
            }
        ),
        // 3. 18 位中国居民身份证号
        RuleDescriptor(
            id: "id-number.cn-18",
            category: .idNumber,
            reason: "中国居民身份证号",
            pattern: #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#,
            isEnabledInConfig: { $0.detectIDNumbers },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidChineseIDCard(candidate)
            }
        ),
        // 4. 银行卡号（13–19 位数字，允许空格或短横分组）
        RuleDescriptor(
            id: "financial.bank-card",
            category: .financial,
            reason: "银行卡号",
            pattern: #"(?<!\d)(?:\d[ \-]?){12,18}\d(?!\d)"#,
            isEnabledInConfig: { $0.detectBankCards },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                // 避免把含多段连字符的普通数字日期（如 2026-01-02-03-04）误判，先排除 18 位身份证号。
                let compact = candidate.replacingOccurrences(of: #"[\s\-]"#, with: "", options: .regularExpression)
                if compact.count == 18, RedactionValidators.isValidChineseIDCard(compact) {
                    return false
                }
                return RedactionValidators.isValidBankCard(candidate)
            }
        ),
        // 5. 邮箱地址
        RuleDescriptor(
            id: "email.standard",
            category: .email,
            reason: "电子邮箱地址",
            pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,24}"#,
            isEnabledInConfig: { $0.detectEmails },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidEmail(candidate)
            }
        ),
        // 6. 手机号（中国大陆 11 位与国际区号格式）
        RuleDescriptor(
            id: "phone.mobile",
            category: .phone,
            reason: "手机号码",
            pattern: #"(?<!\d)(?:\+\d{1,3}[\s\-]?(?:\(\d{1,4}\)[\s\-]?)?(?:\d[\s\-]?){7,13}\d|(?:\+?86[\s\-]?)?1[3-9]\d[\s\-]?\d{4}[\s\-]?\d{4})(?!\d)"#,
            isEnabledInConfig: { $0.detectPhones },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidPhone(candidate)
            }
        ),
        // 6b. 中国大陆固定电话 / 座机（显式区号分隔）
        RuleDescriptor(
            id: "phone.landline",
            category: .phone,
            reason: "固定电话号码",
            pattern: #"(?<!\d)0(?:10|2\d|[3-9]\d{2})[\-\s]\d{7,8}(?!\d)"#,
            isEnabledInConfig: { $0.detectPhones },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidChineseLandline(candidate)
            }
        ),
        // 7. 中国大陆车牌号（普通燃油与新能源绿牌）
        RuleDescriptor(
            id: "vehicle.cn-license-plate",
            category: .idNumber,
            reason: "车牌号",
            pattern: #"(?<![\p{Han}A-Za-z0-9])[京津沪渝冀豫云辽黑湘皖鲁新苏浙赣鄂桂甘晋蒙陕吉闽贵粤青藏川宁琼][A-HJ-NP-Z][·•\s\-]?(?:[DF][A-HJ-NP-Z0-9]\d{4}|\d{5}[DF]|[A-HJ-NP-Z0-9]{4}[A-HJ-NP-Z0-9挂学警港澳])(?![A-Za-z0-9])"#,
            isEnabledInConfig: { $0.detectLicensePlates },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidChineseLicensePlate(candidate)
            }
        ),
        // 8a. 公网 IPv4 地址（默认开启；自动豁免内网、回环、子网掩码与公共 DNS）
        RuleDescriptor(
            id: "ip.public.v4",
            category: .internalHost,
            reason: "公网 IPv4 地址",
            pattern: #"(?:\d{1,3}\.){3}\d{1,3}"#,
            isEnabledInConfig: { $0.detectPublicIPAddresses },
            defaultEnabledState: { $0.enableIPByDefault },
            validator: { candidate, line, range in
                RedactionValidators.isValidIPAddress(candidate, in: line, matchRange: range)
                    && PublicEntityGuard.classifyIPAddress(candidate) == .publicNetwork
            }
        ),
        // 8b. 内网 / 私有 IPv4 地址（默认关闭，用户可按需开启）
        RuleDescriptor(
            id: "ip.private.v4",
            category: .internalHost,
            reason: "内网 IPv4 地址",
            pattern: #"(?:\d{1,3}\.){3}\d{1,3}"#,
            isEnabledInConfig: { $0.detectPrivateIPAddresses },
            defaultEnabledState: { $0.enableIPByDefault },
            validator: { candidate, line, range in
                RedactionValidators.isValidIPAddress(candidate, in: line, matchRange: range)
                    && PublicEntityGuard.classifyIPAddress(candidate) == .privateNetwork
            }
        ),
        // 9a. 公网 IPv6 地址（默认开启；完整支持中间/首尾 `::` 压缩格式）
        RuleDescriptor(
            id: "ip.public.v6",
            category: .internalHost,
            reason: "公网 IPv6 地址",
            pattern: #"(?<![A-Fa-f0-9:])(?:[A-Fa-f0-9]{1,4}(?::{1,2}[A-Fa-f0-9]{1,4}){1,7}|(?:[A-Fa-f0-9]{1,4}:){1,7}:|::(?:[A-Fa-f0-9]{1,4}:){0,6}[A-Fa-f0-9]{1,4})(?![A-Fa-f0-9:])"#,
            isEnabledInConfig: { $0.detectPublicIPAddresses },
            defaultEnabledState: { $0.enableIPByDefault },
            validator: { candidate, line, range in
                RedactionValidators.isValidIPAddress(candidate, in: line, matchRange: range)
                    && PublicEntityGuard.classifyIPAddress(candidate) == .publicNetwork
            }
        ),
        // 9b. 内网 / 私有 IPv6 地址（ULA / 链路本地，默认关闭）
        RuleDescriptor(
            id: "ip.private.v6",
            category: .internalHost,
            reason: "内网 IPv6 地址",
            pattern: #"(?<![A-Fa-f0-9:])(?:[A-Fa-f0-9]{1,4}(?::{1,2}[A-Fa-f0-9]{1,4}){1,7}|(?:[A-Fa-f0-9]{1,4}:){1,7}:|::(?:[A-Fa-f0-9]{1,4}:){0,6}[A-Fa-f0-9]{1,4})(?![A-Fa-f0-9:])"#,
            isEnabledInConfig: { $0.detectPrivateIPAddresses },
            defaultEnabledState: { $0.enableIPByDefault },
            validator: { candidate, line, range in
                RedactionValidators.isValidIPAddress(candidate, in: line, matchRange: range)
                    && PublicEntityGuard.classifyIPAddress(candidate) == .privateNetwork
            }
        ),
        // 10. 网卡 MAC 地址（默认关闭）
        RuleDescriptor(
            id: "network.mac-address",
            category: .internalHost,
            reason: "MAC 地址",
            pattern: #"(?<![A-Fa-f0-9:\-])(?:[0-9A-Fa-f]{2}[:\-]){5}[0-9A-Fa-f]{2}(?![A-Fa-f0-9:\-])"#,
            isEnabledInConfig: { $0.detectMACAddresses },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidMACAddress(candidate)
            }
        ),
        // 11. 网址与链接（HTTP/HTTPS，默认关闭）
        RuleDescriptor(
            id: "network.url",
            category: .internalHost,
            reason: "网址与链接",
            pattern: #"https?://[^\s<>"{}|\\^`\[\]（）【】，。；！？]+"#,
            isEnabledInConfig: { $0.detectURLs },
            defaultEnabledState: { _ in true },
            validator: { candidate, _, _ in
                RedactionValidators.isValidURL(candidate)
            }
        ),
    ]

    /// 对所有 OCR 行执行结构化规则、跨行长 Token 拼接与自定义关键词/正则匹配；
    /// 传入 `sceneGraph` 时，跨行长 Token 拼接严格限定在同一 `ScreenRegion` 内，避免跨栏误拼。
    public func detect(
        in lines: [OCRLine],
        config: RedactionConfig,
        sceneGraph: ScreenSceneGraph? = nil
    ) -> RuleEngineResult {
        var matches: [RuleMatch] = []
        var invalidRegexes: [InvalidCustomRegex] = []

        // 1. 编译已启用的内置规则。
        let activeBuiltInRules: [(RuleDescriptor, NSRegularExpression)] = Self.builtInRules.compactMap { rule in
            guard rule.isEnabledInConfig(config) else { return nil }
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) else {
                BlinkLog.redaction.error("built-in regex failed to compile for rule \(rule.id)")
                return nil
            }
            return (rule, regex)
        }

        // 2. 逐行执行内置结构化规则。
        for line in lines {
            for (rule, regex) in activeBuiltInRules {
                let nsRange = NSRange(line.text.startIndex ..< line.text.endIndex, in: line.text)
                let results = regex.matches(in: line.text, options: [], range: nsRange)
                for result in results {
                    guard let range = Range(result.range, in: line.text) else { continue }
                    let candidate = String(line.text[range])
                    guard rule.validator(candidate, line.text, range) else { continue }

                    let style = config.resolvedStyle(for: rule.category)

                    matches.append(
                        RuleMatch(
                            ruleID: rule.id,
                            category: rule.category,
                            source: .rule(ruleID: rule.id),
                            style: style,
                            reason: rule.reason,
                            isEnabled: rule.defaultEnabledState(config),
                            spans: [LineSpan(lineIndex: line.index, range: range)],
                            matchedText: candidate
                        )
                    )
                }
            }
        }

        // 3. 跨行断开长 Token 相邻行拼接二次匹配（存在 sceneGraph 时禁止跨越不同 ScreenRegion 拼接）。
        if config.detectCredentials, lines.count >= 2 {
            let credentialRules = activeBuiltInRules.filter { $0.0.category == .credential }
            let singleLineCredentialRangesByLine = Dictionary(
                grouping: matches.filter { $0.category == .credential && $0.spans.count == 1 },
                by: { $0.spans[0].lineIndex }
            ).mapValues { $0.map(\.spans[0].range) }
            let regionByLine: [Int: String] = sceneGraph.map {
                StructuredFastMatcher.lineRegionMap(in: $0, ocrLines: lines)
            } ?? [:]
            matches.append(
                contentsOf: detectCrossLineTokens(
                    in: lines,
                    credentialRules: credentialRules,
                    existingCredentialRangesByLine: singleLineCredentialRangesByLine,
                    regionByLine: regionByLine,
                    style: config.resolvedStyle(for: .credential)
                )
            )
        }

        // 4. 用户自定义关键词（大小写与全半角不敏感）。
        let keywords = config.customKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !keywords.isEmpty {
            let customStyle = config.resolvedStyle(for: .custom)
            for line in lines {
                for keyword in keywords {
                    let ranges = TextNormalizer.findAllMatches(
                        of: keyword,
                        in: line.text,
                        stripWhitespace: false
                    )
                    for range in ranges {
                        matches.append(
                            RuleMatch(
                                ruleID: "custom.keyword",
                                category: .custom,
                                source: .keyword,
                                style: customStyle,
                                reason: "命中自定义关键词",
                                isEnabled: true,
                                spans: [LineSpan(lineIndex: line.index, range: range)],
                                matchedText: String(line.text[range])
                            )
                        )
                    }
                }
            }
        }

        // 5. 用户自定义正则表达式（非法正则安全忽略并记录错误）。
        let customRegexStyle = config.resolvedStyle(for: .custom)
        for rawPattern in config.customRegexPatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }

            let compiled: Regex<AnyRegexOutput>
            do {
                compiled = try Regex(pattern)
            } catch {
                let message = error.localizedDescription
                BlinkLog.redaction.error("invalid custom regex ignored: \(pattern), error: \(message)")
                invalidRegexes.append(InvalidCustomRegex(pattern: pattern, errorDescription: message))
                continue
            }

            for line in lines {
                for regexMatch in line.text.matches(of: compiled) {
                    let range = regexMatch.range
                    guard !range.isEmpty else { continue }
                    matches.append(
                        RuleMatch(
                            ruleID: "custom.regex",
                            category: .custom,
                            source: .rule(ruleID: "custom.regex"),
                            style: customRegexStyle,
                            reason: "命中自定义正则",
                            isEnabled: true,
                            spans: [LineSpan(lineIndex: line.index, range: range)],
                            matchedText: String(line.text[range])
                        )
                    )
                }
            }
        }

        return RuleEngineResult(matches: matches, invalidCustomRegexes: invalidRegexes)
    }

    /// 拼接相邻行的行尾非空白段与下行行首非空白段，捕获被换行截断的长 Token。
    private func detectCrossLineTokens(
        in lines: [OCRLine],
        credentialRules: [(RuleDescriptor, NSRegularExpression)],
        existingCredentialRangesByLine: [Int: [Range<String.Index>]],
        regionByLine: [Int: String],
        style: RedactionStyle
    ) -> [RuleMatch] {
        var crossMatches: [RuleMatch] = []
        guard !credentialRules.isEmpty else { return [] }

        for idx in 0 ..< (lines.count - 1) {
            let currentLine = lines[idx]
            let nextLine = lines[idx + 1]

            // 禁止跨越不同宏观界面区域（如 sidebar 与 main）拼接长 Token。
            if let r1 = regionByLine[currentLine.index],
               let r2 = regionByLine[nextLine.index],
               r1 != r2
            {
                continue
            }

            // 相邻两行垂直间距过大时属于不同段落，不做跨行 Token 拼接。
            if !currentLine.bounds.isEmpty, !nextLine.bounds.isEmpty {
                let verticalGap = nextLine.bounds.rect.minY - currentLine.bounds.rect.maxY
                let maxLineHeight = max(currentLine.bounds.rect.height, nextLine.bounds.rect.height)
                if verticalGap > maxLineHeight * 2.0 {
                    continue
                }
            }

            guard let tailRange = trailingTokenRange(in: currentLine.text),
                  let headRange = leadingTokenRange(in: nextLine.text)
            else {
                continue
            }

            let tail = String(currentLine.text[tailRange])
            let head = String(nextLine.text[headRange])
            guard !tail.isEmpty, !head.isEmpty else { continue }

            // 若当前行尾本身已命中完整凭证，且下一行首段是纯字母普通词（无数字与常见 Token 符号），
            // 则视为独立新行正文，避免贪婪吞并下一行普通单词。
            let tailAlreadyCredential = (existingCredentialRangesByLine[currentLine.index] ?? [])
                .contains { existing in
                    existing.lowerBound <= tailRange.lowerBound && existing.upperBound >= tailRange.upperBound
                }
            if tailAlreadyCredential {
                let headLooksLikeContinuation = head.contains { ch in
                    ch.isASCII && (ch.isNumber || ch == "_" || ch == "-" || ch == "+" || ch == "/" || ch == "=")
                }
                if !headLooksLikeContinuation {
                    continue
                }
            }

            let combined = tail + head
            guard combined.count >= 20 else { continue }

            let seamUTF16 = tail.utf16.count
            let nsRange = NSRange(combined.startIndex ..< combined.endIndex, in: combined)

            var matchedSeam = false
            for (rule, regex) in credentialRules {
                if matchedSeam { break }
                let results = regex.matches(in: combined, options: [], range: nsRange)
                for result in results {
                    let matchStartUTF16 = result.range.location
                    let matchEndUTF16 = result.range.location + result.range.length
                    // 仅保留确实跨越换行接缝的匹配。
                    guard matchStartUTF16 < seamUTF16, matchEndUTF16 > seamUTF16 else {
                        continue
                    }
                    guard let combinedRange = Range(result.range, in: combined) else { continue }
                    let candidate = String(combined[combinedRange])
                    guard rule.validator(candidate, combined, combinedRange) else { continue }

                    // 将接缝两侧分别映射回两行的原始字符范围。
                    let leftStartOffset = matchStartUTF16
                    let leftLength = seamUTF16 - matchStartUTF16
                    let rightLength = matchEndUTF16 - seamUTF16

                    guard let leftStart = currentLine.text.utf16.index(
                        tailRange.lowerBound,
                        offsetBy: leftStartOffset,
                        limitedBy: tailRange.upperBound
                    ),
                        let leftEnd = currentLine.text.utf16.index(
                            leftStart,
                            offsetBy: leftLength,
                            limitedBy: tailRange.upperBound
                        ),
                        let rightEnd = nextLine.text.utf16.index(
                            headRange.lowerBound,
                            offsetBy: rightLength,
                            limitedBy: headRange.upperBound
                        )
                    else {
                        continue
                    }

                    let leftRange = leftStart ..< leftEnd
                    let rightRange = headRange.lowerBound ..< rightEnd
                    guard !leftRange.isEmpty, !rightRange.isEmpty else { continue }

                    crossMatches.append(
                        RuleMatch(
                            ruleID: "\(rule.id).multiline",
                            category: .credential,
                            source: .rule(ruleID: rule.id),
                            style: style,
                            reason: "跨行密钥或访问令牌",
                            isEnabled: true,
                            spans: [
                                LineSpan(lineIndex: currentLine.index, range: leftRange),
                                LineSpan(lineIndex: nextLine.index, range: rightRange),
                            ],
                            matchedText: candidate
                        )
                    )
                    matchedSeam = true
                    break
                }
            }
        }

        return crossMatches
    }

    private func trailingTokenRange(in text: String) -> Range<String.Index>? {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        guard end > text.startIndex else { return nil }

        var start = end
        while start > text.startIndex {
            let prev = text.index(before: start)
            // 遇到赋值等号即停止，避免跨过 `API_KEY=sk-...` 左侧键名。
            if text[prev] != "=", isTokenCharacter(text[prev]) {
                start = prev
            } else {
                break
            }
        }
        return start < end ? (start ..< end) : nil
    }

    private func leadingTokenRange(in text: String) -> Range<String.Index>? {
        var start = text.startIndex
        while start < text.endIndex, text[start].isWhitespace {
            start = text.index(after: start)
        }
        guard start < text.endIndex else { return nil }

        var end = start
        while end < text.endIndex, isTokenCharacter(text[end]) {
            end = text.index(after: end)
        }
        return start < end ? (start ..< end) : nil
    }

    private func isTokenCharacter(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "." || ch == "+" || ch == "/" || ch == "="
    }
}
