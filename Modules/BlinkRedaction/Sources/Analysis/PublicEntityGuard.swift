import Foundation
import BlinkCore

/// 公共实体、开发符号、特殊 IP 与空值占位守卫（Tier C 豁免集）：
/// 与地理分级共同解决「地区只是问题之一」的同类无语境误打。
public enum PublicEntityGuard {
    // MARK: - 1. 知名公共品牌、软件平台与大型公共机构（小写归一化）

    private static let publicBrands: Set<String> = [
        // 国际科技、云与开源平台
        "apple", "apple inc", "apple inc.", "google", "alphabet", "github", "gitlab", "bitbucket",
        "microsoft", "azure", "amazon", "aws", "meta", "facebook", "instagram", "whatsapp",
        "openai", "chatgpt", "anthropic", "claude", "gemini", "deepmind", "nvidia", "amd", "intel", "arm",
        "cloudflare", "vercel", "netlify", "heroku", "digitalocean", "linode", "oracle", "ibm", "sap",
        "stripe", "paypal", "visa", "mastercard", "american express", "amex",
        "docker", "kubernetes", "k8s", "homebrew", "npm", "pypi", "cargo", "swift", "xcode", "tuist",
        "macos", "ios", "ipados", "watchos", "visionos", "linux", "ubuntu", "debian", "windows", "android",
        "chrome", "safari", "firefox", "edge", "arc", "vscode", "cursor", "jetbrains", "intellij",
        "notion", "figma", "linear", "jira", "confluence", "slack", "discord", "zoom", "teams", "telegram",
        "twitter", "x", "linkedin", "reddit", "youtube", "netflix", "spotify", "uber", "airbnb", "starbucks",
        "ollama", "huggingface", "hugging face", "lm studio", "deepseek", "qwen", "llama", "mistral",
        // 中文常见平台、软件、公共银行与快递
        "苹果", "谷歌", "微软", "亚马逊", "华为", "小米", "腾讯", "阿里", "阿里巴巴", "字节跳动", "百度",
        "京东", "美团", "拼多多", "网易", "哔哩哔哩", "b站", "小红书", "抖音", "快手", "知乎", "微博",
        "微信", "企业微信", "支付宝", "钉钉", "飞书", "淘宝", "天猫", "高德", "高德地图", "滴滴",
        "顺丰", "顺丰速运", "中通", "圆通", "申通", "韵达", "极兔", "中国邮政", "ems", "京东物流",
        "中国银行", "工商银行", "中国工商银行", "建设银行", "中国建设银行", "农业银行", "中国农业银行",
        "交通银行", "招商银行", "邮储银行", "中国邮政储蓄银行", "浦发银行", "中信银行", "光大银行",
        "民生银行", "兴业银行", "平安银行", "华夏银行", "广发银行", "银联", "中国银联",
        "星巴克", "麦当劳", "肯德基", "瑞幸", "瑞幸咖啡",
    ]

    // MARK: - 2. 空值与状态占位词

    private static let emptyPlaceholders: Set<String> = [
        "无", "暂无", "未知", "未填写", "未设置", "未绑定", "未认证", "未开通", "未配置", "空", "不限",
        "面议", "保密", "私密", "默认", "自动", "手动", "正常", "启用", "禁用", "已开启", "已关闭",
        "已连接", "未连接", "已绑定", "已完成", "进行中", "待处理", "成功", "失败", "男", "女",
        "n/a", "na", "none", "null", "nil", "empty", "unknown", "unset", "unassigned", "pending",
        "enabled", "disabled", "active", "inactive", "connected", "disconnected", "normal", "default",
        "true", "false", "yes", "no", "ok", "-", "--", "---", "—", "/", "*",
    ]

    // MARK: - 3. 开发符号正则（UUID、40 位 Git SHA、前端构建 hash）

    private static let uuidRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
        options: []
    )

    private static let gitSHARegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[0-9a-f]{40}$"#,
        options: []
    )

    private static let bundleAssetHashRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[A-Za-z0-9_\-]+\.[0-9a-fA-F]{8,32}\.(?:js|mjs|cjs|css|map|wasm|png|jpg|svg|woff2?)$"#,
        options: [.caseInsensitive]
    )

    private static let devContextHints: Set<String> = [
        "commit", "sha", "sha1", "sha256", "git", "rev", "revision", "hash", "digest",
        "uuid", "guid", "trace", "traceid", "requestid", "reqid", "spanid", "etag", "checksum",
    ]

    /// 判断候选组织/文本是否属于知名公共品牌、软件或大型公共机构。
    public static func isPublicBrandOrOrganization(_ text: String) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return publicBrands.contains(normalized)
    }

    /// 判断候选字段值是否为空值占位词或非隐私状态词（不应被字段直驱打黑）。
    public static func isEmptyPlaceholder(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if emptyPlaceholders.contains(lower) {
            return true
        }
        // 纯符号或纯掩码星号（例如 "****"、"••••"、"138****8000" 已经脱敏无需再盖）
        if trimmed.allSatisfy({ $0 == "*" || $0 == "•" || $0 == "-" || $0 == "—" || $0 == "·" || $0 == " " }) {
            return true
        }
        return false
    }

    /// 判断高熵候选串是否属于常见开发符号（UUID / 40 位 Git Commit SHA / 前端静态资源 hash），
    /// 避免被 `credential.high-entropy` 无语境强打。
    public static func isDevArtifact(_ candidate: String, inLine lineText: String? = nil, governingLabel: String? = nil) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let nsRange = NSRange(trimmed.startIndex ..< trimmed.endIndex, in: trimmed)

        // 若治理标签显式是密钥/令牌，则不豁免。
        if let label = governingLabel, case .sensitive(.credential) = FieldLabelLexicon.evaluatePolicy(for: label) {
            return false
        }

        if let uuidRegex, uuidRegex.firstMatch(in: trimmed, options: [], range: nsRange) != nil {
            return true
        }

        if let bundleAssetHashRegex, bundleAssetHashRegex.firstMatch(in: trimmed, options: [], range: nsRange) != nil {
            return true
        }

        // 40 位纯小写十六进制（标准 Git Commit SHA-1）：除非明确带密钥语境，否则按开发摘要豁免。
        if let gitSHARegex, gitSHARegex.firstMatch(in: trimmed, options: [], range: nsRange) != nil {
            let lineLower = (lineText ?? "").lowercased()
            let looksLikeSecretLine = lineLower.contains("secret") || lineLower.contains("token") || lineLower.contains("api_key") || lineLower.contains("apikey") || lineLower.contains("password")
            if !looksLikeSecretLine {
                return true
            }
        }

        // 若所在行或治理标签明确带 commit/traceid/requestid/digest 等开发上下文，也豁免通用高熵串。
        if let label = governingLabel {
            let norm = FieldLabelLexicon.normalize(label)
            if devContextHints.contains(where: { norm.contains($0) }) {
                return true
            }
        }
        if let lineText {
            let lower = lineText.lowercased()
            if devContextHints.contains(where: { lower.contains("\($0):") || lower.contains("\($0)=") || lower.contains("\($0) ") }) {
                if !lower.contains("secret"), !lower.contains("token"), !lower.contains("key"), !lower.contains("password") {
                    return true
                }
            }
        }

        return false
    }

    /// 判断 IPv4/IPv6 是否属于非敏感特殊地址（回环、通配、子网掩码、常见公共 DNS）。
    public static func isNonSensitiveIP(_ ip: String) -> Bool {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "127.0.0.1", "0.0.0.0", "::1", "::",
             "8.8.8.8", "8.8.4.4", "1.1.1.1", "1.0.0.1",
             "9.9.9.9", "223.5.5.5", "223.6.6.6", "114.114.114.114", "119.29.29.29":
            return true
        default:
            // 子网掩码（如 255.255.255.0 / 255.255.0.0 / 255.255.255.255）
            if trimmed.hasPrefix("255.255.") {
                return true
            }
            return false
        }
    }

    /// 判断已过 Luhn 校验的 13–19 位数字是否具备常见银行卡 BIN 前缀（银联 62 / Visa 4 / MasterCard 51-55 & 2221-2720 / Amex 34 & 37 / JCB 35 / Discover 6011 & 65）。
    public static func hasKnownBankCardBIN(_ candidate: String) -> Bool {
        let digits = candidate.filter { $0.isASCII && $0.isNumber }
        guard (13 ... 19).contains(digits.count) else { return false }
        if digits.hasPrefix("62") && (16 ... 19).contains(digits.count) { return true }
        if digits.hasPrefix("4") && (digits.count == 13 || digits.count == 16 || digits.count == 19) { return true }
        if (digits.hasPrefix("34") || digits.hasPrefix("37")) && digits.count == 15 { return true }
        if digits.hasPrefix("6011") || digits.hasPrefix("65") { return true }
        if let prefix2 = Int(digits.prefix(2)), (51 ... 55).contains(prefix2), digits.count == 16 { return true }
        if let prefix4 = Int(digits.prefix(4)), (2221 ... 2720).contains(prefix4), digits.count == 16 { return true }
        if let prefix4 = Int(digits.prefix(4)), (3528 ... 3589).contains(prefix4), (16 ... 19).contains(digits.count) { return true }
        return false
    }
}
