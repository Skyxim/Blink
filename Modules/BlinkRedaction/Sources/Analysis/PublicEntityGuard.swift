import Foundation
import BlinkCore
import Network

/// IP 地址归属范围分类（基于 RFC 保留段按字节精确判定）。
public enum IPAddressScope: String, Sendable, Hashable {
    /// 可全球路由的公网 IPv4 / IPv6 地址（默认打码）。
    case publicNetwork
    /// 内网 / 私有 / 共享地址段（RFC 1918、CGNAT 100.64/10、链路本地 169.254/16、FakeIP/基准 198.18/15、IPv6 ULA fc00::/7、fe80::/10；默认关闭，可按需开启）。
    case privateNetwork
    /// 非敏感特殊地址（回环、未指定、子网掩码/组播/保留段、文档示例网段、常见公共 DNS 服务器；始终放行）。
    case nonSensitive
}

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

    /// 常见公共 DNS IPv4 地址（始终按非敏感放行）。
    private static let wellKnownPublicDNSv4: Set<String> = [
        "1.1.1.1", "1.0.0.1",
        "8.8.8.8", "8.8.4.4",
        "9.9.9.9", "149.112.112.112",
        "208.67.222.222", "208.67.220.220",
        "223.5.5.5", "223.6.6.6",
        "114.114.114.114", "114.114.115.115",
        "119.29.29.29", "180.76.76.76",
    ]

    /// 常见公共 DNS IPv6 地址字节表示（支持压缩与展开写法统一比对）。
    private static let wellKnownPublicDNSv6Raw: Set<Data> = Set(
        [
            "2606:4700:4700::1111", "2606:4700:4700::1001",
            "2001:4860:4860::8888", "2001:4860:4860::8844",
            "2620:fe::fe", "2620:fe::9",
            "2400:3200::1", "2400:3200:baba::1",
        ].compactMap { IPv6Address($0)?.rawValue }
    )

    /// 对 IPv4 / IPv6 文本执行精确 RFC 范围分类；支持剥离外层 `[...]`、`%zone`、CIDR `/prefix` 及 IPv4 `:port`。
    /// 非合法 IP 字符串返回 `nil`。
    public static func classifyIPAddress(_ raw: String) -> IPAddressScope? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        // 剥离 CIDR 前缀长度（如 192.168.1.0/24、2001:db8::/32）。
        if let slashIndex = candidate.firstIndex(of: "/") {
            let suffix = candidate[candidate.index(after: slashIndex)...]
            guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            candidate = String(candidate[..<slashIndex])
        }

        // 剥离方括号与可选端口（如 [fe80::1]:8080）。
        if candidate.hasPrefix("[") {
            guard let closeIndex = candidate.firstIndex(of: "]") else { return nil }
            let afterBracket = candidate[candidate.index(after: closeIndex)...]
            if !afterBracket.isEmpty {
                guard afterBracket.hasPrefix(":") else { return nil }
                let port = afterBracket.dropFirst()
                guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            }
            candidate = String(candidate[candidate.index(after: candidate.startIndex) ..< closeIndex])
        }

        // 剥离 IPv6 接口区域后缀（如 fe80::1%en0）。
        if let percentIndex = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<percentIndex])
        }

        // 仅含单个冒号时视为 IPv4:port 并剥离端口。
        let colonCount = candidate.filter { $0 == ":" }.count
        if colonCount == 1, let colonIndex = candidate.firstIndex(of: ":") {
            let port = candidate[candidate.index(after: colonIndex)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            candidate = String(candidate[..<colonIndex])
        }

        if let ipv4 = IPv4Address(candidate) {
            let bytes = Array(ipv4.rawValue)
            return classifyIPv4Bytes(bytes, canonicalString: candidate.lowercased())
        }

        if colonCount >= 2, let ipv6 = IPv6Address(candidate) {
            return classifyIPv6Address(ipv6)
        }

        return nil
    }

    /// 判断是否为可全球路由的公网 IP。
    public static func isPublicIP(_ ip: String) -> Bool {
        classifyIPAddress(ip) == .publicNetwork
    }

    /// 判断是否为内网 / 私有 / 共享地址段 IP。
    public static func isPrivateIP(_ ip: String) -> Bool {
        classifyIPAddress(ip) == .privateNetwork
    }

    /// 判断 IPv4/IPv6 是否属于非敏感特殊地址（回环、未指定、子网掩码/保留、文档网段、常见公共 DNS）。
    public static func isNonSensitiveIP(_ ip: String) -> Bool {
        classifyIPAddress(ip) == .nonSensitive
    }

    private static func classifyIPv4Bytes(_ bytes: [UInt8], canonicalString: String) -> IPAddressScope {
        guard bytes.count == 4 else { return .nonSensitive }
        let b0 = bytes[0]
        let b1 = bytes[1]
        let b2 = bytes[2]

        // 1. 始终放行的特殊/公共基础设施地址：
        // - 0.0.0.0/8 (未指定)
        // - 127.0.0.0/8 (回环)
        // - 192.0.0.0/24 (IETF 协议保留)
        // - 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24 (RFC 5737 文档示例)
        // - 224.0.0.0/4 (组播), 240.0.0.0/4 (保留与子网掩码/广播 255.x.x.x)
        // - 常见公共 DNS 服务器
        if b0 == 0 || b0 == 127 || b0 >= 224 {
            return .nonSensitive
        }
        if (b0 == 192 && b1 == 0 && (b2 == 0 || b2 == 2))
            || (b0 == 198 && b1 == 51 && b2 == 100)
            || (b0 == 203 && b1 == 0 && b2 == 113)
        {
            return .nonSensitive
        }
        if wellKnownPublicDNSv4.contains(canonicalString) {
            return .nonSensitive
        }

        // 2. 内网 / 私有 / 共享地址段：
        // - 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 (RFC 1918)
        // - 100.64.0.0/10 (RFC 6598 CGNAT / Tailscale 等虚拟专网)
        // - 169.254.0.0/16 (RFC 3927 链路本地)
        // - 198.18.0.0/15 (RFC 2544 基准测试 / 常见代理 FakeIP 网段)
        if b0 == 10
            || (b0 == 172 && (16 ... 31).contains(b1))
            || (b0 == 192 && b1 == 168)
            || (b0 == 100 && (64 ... 127).contains(b1))
            || (b0 == 169 && b1 == 254)
            || (b0 == 198 && (b1 == 18 || b1 == 19))
        {
            return .privateNetwork
        }

        return .publicNetwork
    }

    private static func classifyIPv6Address(_ ipv6: IPv6Address) -> IPAddressScope {
        let raw = ipv6.rawValue
        let bytes = Array(raw)
        guard bytes.count == 16 else { return .nonSensitive }

        // IPv4 映射地址 ::ffff:a.b.c.d → 按内嵌 IPv4 判定。
        let isIPv4Mapped = bytes[0 ..< 10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            let v4Bytes = Array(bytes[12 ..< 16])
            let v4String = v4Bytes.map(String.init).joined(separator: ".")
            return classifyIPv4Bytes(v4Bytes, canonicalString: v4String)
        }

        // 1. 非敏感特殊地址：:: (未指定)、::1 (回环)、ff00::/8 (组播)、2001:db8::/32 (文档示例)、公共 DNS。
        let isUnspecified = bytes.allSatisfy { $0 == 0 }
        let isLoopback = bytes[0 ..< 15].allSatisfy { $0 == 0 } && bytes[15] == 1
        let isMulticast = bytes[0] == 0xFF
        let isDocumentation = bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8
        if isUnspecified || isLoopback || isMulticast || isDocumentation || wellKnownPublicDNSv6Raw.contains(raw) {
            return .nonSensitive
        }

        // 2. 内网 / 私有地址段：fc00::/7 (ULA)、fe80::/10 (链路本地)、fec0::/10 (站点本地)。
        let isULA = (bytes[0] & 0xFE) == 0xFC
        let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
        let isSiteLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0
        if isULA || isLinkLocal || isSiteLocal {
            return .privateNetwork
        }

        return .publicNetwork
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
