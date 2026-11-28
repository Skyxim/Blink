import CoreGraphics
import Foundation
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("结构化规则与校验器测试", .timeLimit(.minutes(1)))
struct RuleRedactionEngineTests {
    private func makeLine(_ text: String, index: Int = 0, y: CGFloat = 20) -> OCRLine {
        OCRLine(
            index: index,
            text: text,
            bounds: PixelRect(x: 10, y: y, width: CGFloat(max(100, text.count * 12)), height: 24)
        )
    }

    @Test("18 位中国身份证号 GB 11643 校验码与出生日期校验")
    func chineseIDCardValidation() {
        // 标准合法示例（含校验位 X 与数字校验位、闰年 2 月 29 日）。
        #expect(RedactionValidators.isValidChineseIDCard("11010519491231002X"))
        #expect(RedactionValidators.isValidChineseIDCard("11010519491231002x"))
        #expect(RedactionValidators.isValidChineseIDCard("440101200002291233") == expectedGB11643Valid("440101200002291233"))

        // 构造一个 2000-02-29（闰年）校验位正确的身份证号与 2001-02-29（非闰年）对比。
        let leapValid = makeValidIDCard(prefix17: "44010120000229123")
        let nonLeapInvalid = makeValidIDCard(prefix17: "44010120010229123")
        #expect(RedactionValidators.isValidChineseIDCard(leapValid))
        #expect(!RedactionValidators.isValidChineseIDCard(nonLeapInvalid))

        // 错误校验位、无效省份码、无效月份均应被拒绝。
        #expect(!RedactionValidators.isValidChineseIDCard("110105194912310021"))
        #expect(!RedactionValidators.isValidChineseIDCard("99010519491231002X"))
        #expect(!RedactionValidators.isValidChineseIDCard("11010519491331002X"))
        #expect(!RedactionValidators.isValidChineseIDCard("11010519491231002"))
    }

    @Test("银行卡号 Luhn 算法与分组格式校验")
    func bankCardLuhnValidation() {
        #expect(RedactionValidators.isValidBankCard("6222 0212 3456 7890 124") == luhnCheck("6222021234567890124"))
        #expect(RedactionValidators.isValidBankCard("4111-1111-1111-1111"))
        #expect(RedactionValidators.isValidBankCard("4111 1111 1111 1111"))
        #expect(!RedactionValidators.isValidBankCard("4111-1111-1111-1112"))
        #expect(!RedactionValidators.isValidBankCard("0000 0000 0000 0000"))
        #expect(!RedactionValidators.isValidBankCard("123456789012"))
    }

    @Test("手机号校验覆盖中国大陆号段与国际区号")
    func phoneValidation() {
        #expect(RedactionValidators.isValidPhone("13812345678"))
        #expect(RedactionValidators.isValidPhone("+86 138-1234-5678"))
        #expect(RedactionValidators.isValidPhone("+1 (415) 555-0199"))
        #expect(!RedactionValidators.isValidPhone("12812345678"))
        #expect(!RedactionValidators.isValidPhone("1381234567"))
    }

    @Test("IPv4 与 IPv6 校验排除常见版本号形态")
    func ipAddressVsVersionNumber() {
        let validIPv4Line = "server host: 192.168.10.25:8080"
        let ipv4Range = validIPv4Line.range(of: "192.168.10.25")!
        #expect(RedactionValidators.isValidIPAddress("192.168.10.25", in: validIPv4Line, matchRange: ipv4Range))

        let validIPv6Line = "listen [2001:db8::1]"
        let ipv6Range = validIPv6Line.range(of: "2001:db8::1")!
        #expect(RedactionValidators.isValidIPAddress("2001:db8::1", in: validIPv6Line, matchRange: ipv6Range))

        let versionVLine = "app v1.2.3.4 released"
        let vRange = versionVLine.range(of: "1.2.3.4")!
        #expect(!RedactionValidators.isValidIPAddress("1.2.3.4", in: versionVLine, matchRange: vRange))

        let versionWordLine = "version 1.2.3.4"
        let wordRange = versionWordLine.range(of: "1.2.3.4")!
        #expect(!RedactionValidators.isValidIPAddress("1.2.3.4", in: versionWordLine, matchRange: wordRange))

        let preReleaseLine = "1.2.3.4-beta"
        let preRange = preReleaseLine.range(of: "1.2.3.4")!
        #expect(!RedactionValidators.isValidIPAddress("1.2.3.4", in: preReleaseLine, matchRange: preRange))

        let fiveSegmentsLine = "oid 1.2.3.4.5"
        let fiveRange = fiveSegmentsLine.range(of: "1.2.3.4")!
        #expect(!RedactionValidators.isValidIPAddress("1.2.3.4", in: fiveSegmentsLine, matchRange: fiveRange))
    }

    @Test("高熵串校验可区分随机密钥与普通代码标识符")
    func highEntropyTokenValidation() {
        let randomSecret = "aB9xK2mP7qR4vW8zN3cF6jH1_!"
        #expect(RedactionValidators.shannonEntropy(randomSecret) >= 3.8)
        #expect(RedactionValidators.isHighEntropyToken(randomSecret))

        // 普通驼峰类名与 URL、短串不应触发高熵规则。
        #expect(!RedactionValidators.isHighEntropyToken("DefaultRedactionPipelineManager"))
        #expect(!RedactionValidators.isHighEntropyToken("https://example.com/v1/users/profile"))
        #expect(!RedactionValidators.isHighEntropyToken("shortKey123"))
        #expect(!RedactionValidators.isHighEntropyToken("aaaaaaaaaaaaaaaaaaaaaaaa"))
    }

    @Test("规则引擎识别全部内置规则并按统一/分类配置分配样式")
    func ruleEngineBuiltInRulesAndStyles() {
        let engine = RuleRedactionEngine()
        let lines = [
            makeLine("phone: 13900139000, email: dev@example.com", index: 0, y: 10),
            makeLine("id: 11010519491231002X card: 4111-1111-1111-1111", index: 1, y: 40),
            makeLine("token: sk-proj-AbCdEf1234567890XyZ99", index: 2, y: 70),
            makeLine("public: 47.98.123.45 lan: 10.0.12.8 and version 1.2.3.4", index: 3, y: 100),
        ]

        // 1. 默认统一风格模式（unifyRedactionStyle = true）：所有类别统一使用默认样式，且 IP 默认仅打公网。
        var unifiedConfig = RedactionConfig.default
        unifiedConfig.defaultTextRedactionStyle = .pixelate
        #expect(unifiedConfig.unifyRedactionStyle == true)
        #expect(unifiedConfig.detectPublicIPAddresses == true)
        #expect(unifiedConfig.detectPrivateIPAddresses == false)

        let unifiedResult = engine.detect(in: lines, config: unifiedConfig)
        let categories = Set(unifiedResult.matches.map(\.category))

        #expect(categories.contains(.phone))
        #expect(categories.contains(.email))
        #expect(categories.contains(.idNumber))
        #expect(categories.contains(.financial))
        #expect(categories.contains(.credential))
        #expect(categories.contains(.internalHost))

        // 默认仅命中公网 IP 47.98.123.45；内网 IP 10.0.12.8 与版本号 1.2.3.4 不命中。
        let ipMatches = unifiedResult.matches.filter { $0.category == .internalHost }
        #expect(ipMatches.count == 1)
        #expect(ipMatches.first?.matchedText == "47.98.123.45")
        #expect(ipMatches.first?.ruleID == "ip.public.v4")

        for match in unifiedResult.matches {
            #expect(match.style == .pixelate)
        }

        // 2. 分类风格模式（unifyRedactionStyle = false）：高敏固定使用 .solidBlock，中低敏使用配置样式。
        var categorizedConfig = unifiedConfig
        categorizedConfig.unifyRedactionStyle = false
        let categorizedResult = engine.detect(in: lines, config: categorizedConfig)

        for match in categorizedResult.matches where match.category.sensitivityLevel == .high {
            #expect(match.style == .solidBlock)
        }
        for match in categorizedResult.matches where match.category == .phone || match.category == .email {
            #expect(match.style == .pixelate)
        }
    }

    @Test("公网 / 内网 IP 分类器与分离开关精确区分 RFC 保留段、公共 DNS 与公网地址")
    func publicVsPrivateIPClassificationAndSeparateToggles() {
        // 1. 范围分类校验
        #expect(PublicEntityGuard.classifyIPAddress("47.98.123.45") == .publicNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("2408:8207:1234::1") == .publicNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("192.168.1.10:8080") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("10.0.0.8") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("172.16.5.20") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("100.64.12.9") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("198.18.0.1") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("fe80::1%en0") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("fd00::1") == .privateNetwork)
        #expect(PublicEntityGuard.classifyIPAddress("::ffff:192.168.0.1") == .privateNetwork)

        // 回环、掩码、文档网段与常见公共 DNS 均属非敏感
        #expect(PublicEntityGuard.classifyIPAddress("127.0.0.1") == .nonSensitive)
        #expect(PublicEntityGuard.classifyIPAddress("0.0.0.0") == .nonSensitive)
        #expect(PublicEntityGuard.classifyIPAddress("255.255.255.0") == .nonSensitive)
        #expect(PublicEntityGuard.classifyIPAddress("8.8.8.8") == .nonSensitive)
        #expect(PublicEntityGuard.classifyIPAddress("1.1.1.1") == .nonSensitive)
        #expect(PublicEntityGuard.classifyIPAddress("2001:db8::1") == .nonSensitive)
        #expect(PublicEntityGuard.classifyIPAddress("::1") == .nonSensitive)

        // 2. 分离开关独立验证
        let engine = RuleRedactionEngine()
        let lines = [
            makeLine("wan 47.98.123.45 lan 192.168.1.8 dns 8.8.8.8 loopback 127.0.0.1 v6 2408:8207:1234::1 ula fd12:3456::1", index: 0),
        ]

        // 默认：只打公网 IP
        let defaultHits = Set(engine.detect(in: lines, config: .default).matches.map(\.matchedText))
        #expect(defaultHits.contains("47.98.123.45"))
        #expect(defaultHits.contains("2408:8207:1234::1"))
        #expect(!defaultHits.contains("192.168.1.8"))
        #expect(!defaultHits.contains("fd12:3456::1"))
        #expect(!defaultHits.contains("8.8.8.8"))
        #expect(!defaultHits.contains("127.0.0.1"))

        // 仅开启内网 IP、关闭公网 IP
        var privateOnly = RedactionConfig.default
        privateOnly.detectPublicIPAddresses = false
        privateOnly.detectPrivateIPAddresses = true
        let privateHits = Set(engine.detect(in: lines, config: privateOnly).matches.map(\.matchedText))
        #expect(privateHits.contains("192.168.1.8"))
        #expect(privateHits.contains("fd12:3456::1"))
        #expect(!privateHits.contains("47.98.123.45"))
        #expect(!privateHits.contains("2408:8207:1234::1"))
        #expect(!privateHits.contains("8.8.8.8"))
    }

    @Test("新增常见类型规则：车牌号、固定电话、MAC 地址与网址受各自开关控制")
    func commonTypeRulesAndIndependentToggles() {
        let engine = RuleRedactionEngine()
        let lines = [
            makeLine("车牌：粤B·12345 新能源：京AD12345 座机：010-88886666", index: 0, y: 10),
            makeLine("mac: A4:83:E7:12:34:56 zero: 00:00:00:00:00:00 url: https://internal.corp.example/admin", index: 1, y: 40),
        ]

        // 默认配置：车牌与固定电话开启，MAC 地址与网址默认关闭
        let defaultHits = Set(engine.detect(in: lines, config: .default).matches.map(\.matchedText))
        #expect(defaultHits.contains("粤B·12345"))
        #expect(defaultHits.contains("京AD12345"))
        #expect(defaultHits.contains("010-88886666"))
        #expect(!defaultHits.contains("A4:83:E7:12:34:56"))
        #expect(!defaultHits.contains("https://internal.corp.example/admin"))

        // 开启 MAC 地址与网址，关闭车牌号
        var customConfig = RedactionConfig.default
        customConfig.detectMACAddresses = true
        customConfig.detectURLs = true
        customConfig.detectLicensePlates = false
        let customHits = Set(engine.detect(in: lines, config: customConfig).matches.map(\.matchedText))
        #expect(customHits.contains("A4:83:E7:12:34:56"))
        #expect(!customHits.contains("00:00:00:00:00:00"))
        #expect(customHits.contains("https://internal.corp.example/admin"))
        #expect(!customHits.contains("粤B·12345"))
        #expect(!customHits.contains("京AD12345"))
    }

    @Test("跨行断开长 Token 相邻行拼接二次匹配可同时回落到两行并遵循样式策略")
    func crossLineTokenDetection() {
        let engine = RuleRedactionEngine()
        let lines = [
            makeLine("export API_KEY=sk-proj-AbCdEf1234", index: 0, y: 10),
            makeLine("567890XyZwVu9876543210 done", index: 1, y: 40),
        ]

        var unifiedConfig = RedactionConfig.default
        unifiedConfig.defaultTextRedactionStyle = .gaussianBlur
        let unifiedResult = engine.detect(in: lines, config: unifiedConfig)
        let unifiedHits = unifiedResult.matches.filter { $0.spans.count == 2 }
        #expect(unifiedHits.count == 1)
        #expect(unifiedHits[0].category == .credential)
        #expect(unifiedHits[0].style == .gaussianBlur)
        #expect(unifiedHits[0].spans.map(\.lineIndex) == [0, 1])

        var categorizedConfig = unifiedConfig
        categorizedConfig.unifyRedactionStyle = false
        let categorizedResult = engine.detect(in: lines, config: categorizedConfig)
        let categorizedHits = categorizedResult.matches.filter { $0.spans.count == 2 }
        #expect(categorizedHits.count == 1)
        #expect(categorizedHits[0].style == .solidBlock)
    }

    @Test("自定义关键词全半角与大小写不敏感，非法自定义正则安全忽略并记录")
    func customKeywordsAndRegexes() {
        let engine = RuleRedactionEngine()
        let lines = [
            makeLine("项目代号：ＰｒｏｊｅｃｔＡｌｐｈａ 内部工单 #TICKET-9921", index: 0),
        ]
        var config = RedactionConfig.default
        config.customKeywords = ["projectalpha"]
        config.customRegexPatterns = ["#TICKET-\\d+", "[unclosed-group"]

        let result = engine.detect(in: lines, config: config)
        let keywordHit = result.matches.first { $0.source == .keyword }
        let regexHit = result.matches.first { $0.ruleID == "custom.regex" }

        #expect(keywordHit?.matchedText == "ＰｒｏｊｅｃｔＡｌｐｈａ")
        #expect(regexHit?.matchedText == "#TICKET-9921")
        #expect(result.invalidCustomRegexes.count == 1)
        #expect(result.invalidCustomRegexes[0].pattern == "[unclosed-group")
    }

    // MARK: - 测试辅助

    private func makeValidIDCard(prefix17: String) -> String {
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let table = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]
        let digits = prefix17.compactMap { Int(String($0)) }
        let sum = zip(digits, weights).reduce(0) { $0 + $1.0 * $1.1 }
        return prefix17 + table[sum % 11]
    }

    private func expectedGB11643Valid(_ id: String) -> Bool {
        makeValidIDCard(prefix17: String(id.prefix(17))) == id.uppercased()
    }

    private func luhnCheck(_ digitsString: String) -> Bool {
        let digits = digitsString.compactMap { Int(String($0)) }
        var sum = 0
        var doubleNext = false
        for d in digits.reversed() {
            var v = d
            if doubleNext {
                v *= 2
                if v > 9 { v -= 9 }
            }
            sum += v
            doubleNext.toggle()
        }
        return sum % 10 == 0
    }
}
