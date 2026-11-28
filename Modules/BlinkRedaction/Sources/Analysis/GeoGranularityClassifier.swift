import Foundation
import BlinkCore

/// 地理实体粒度分级（依据 HIPAA Safe Harbor 与截图隐私共享习惯）：
/// - `macroRegion`：国家、州/省、城市、大洲等宏观地名，单独出现默认不打码；
/// - `fineAddress`：包含街道门牌、楼栋房号或邮编的细粒度住址，整段打码；
/// - `poi`：商圈、地标、建筑名等未定地名，默认仅作低分建议项。
public enum GeoGranularity: String, Sendable, Hashable {
    case macroRegion
    case fineAddress
    case poi
}

/// 地理分级分类器：
/// 结合内置静态宏观地名库（国家 / 州省 / 城市）、中英文细粒度住址语法与 `NSDataDetector(.address)` 街道组件校验，
/// 彻底解决 `United States`、`California`、`广东省`、`北京` 被误当住址强打的问题。
public enum GeoGranularityClassifier {
    // MARK: - 宏观地名库（小写归一化）

    private static let countriesAndContinents: Set<String> = [
        // 中文国家与地区、大洲
        "中国", "中华人民共和国", "中国大陆", "中国香港", "中国台湾", "中国澳门", "香港", "台湾", "澳门",
        "美国", "美利坚合众国", "英国", "日本", "韩国", "朝鲜", "新加坡", "马来西亚", "泰国", "越南",
        "印度", "印度尼西亚", "印尼", "菲律宾", "澳大利亚", "澳洲", "新西兰", "加拿大", "墨西哥", "巴西",
        "阿根廷", "智利", "哥伦比亚", "德国", "法国", "意大利", "西班牙", "葡萄牙", "荷兰", "比利时",
        "瑞士", "奥地利", "瑞典", "挪威", "丹麦", "芬兰", "冰岛", "爱尔兰", "波兰", "捷克", "匈牙利",
        "希腊", "土耳其", "俄罗斯", "乌克兰", "以色列", "阿联酋", "沙特阿拉伯", "沙特", "埃及", "南非",
        "亚洲", "欧洲", "北美洲", "南美洲", "非洲", "大洋洲", "南极洲", "北美", "亚太", "全球",
        // 英文国家与缩写、大洲
        "china", "prc", "people's republic of china", "hong kong", "taiwan", "macau", "macao",
        "united states", "united states of america", "usa", "us", "u.s.", "u.s.a.", "america",
        "united kingdom", "uk", "u.k.", "great britain", "britain", "england", "scotland", "wales",
        "japan", "south korea", "korea", "north korea", "singapore", "malaysia", "thailand", "vietnam",
        "india", "indonesia", "philippines", "australia", "new zealand", "canada", "mexico", "brazil",
        "argentina", "chile", "colombia", "germany", "france", "italy", "spain", "portugal", "netherlands",
        "belgium", "switzerland", "austria", "sweden", "norway", "denmark", "finland", "iceland", "ireland",
        "poland", "czechia", "czech republic", "hungary", "greece", "turkey", "russia", "ukraine",
        "israel", "united arab emirates", "uae", "saudi arabia", "egypt", "south africa",
        "asia", "europe", "north america", "south america", "africa", "oceania", "antarctica", "apac", "emea",
    ]

    private static let chinaProvinces: Set<String> = [
        "北京", "北京市", "天津", "天津市", "上海", "上海市", "重庆", "重庆市",
        "河北", "河北省", "山西", "山西省", "辽宁", "辽宁省", "吉林", "吉林省", "黑龙江", "黑龙江省",
        "江苏", "江苏省", "浙江", "浙江省", "安徽", "安徽省", "福建", "福建省", "江西", "江西省",
        "山东", "山东省", "河南", "河南省", "湖北", "湖北省", "湖南", "湖南省", "广东", "广东省",
        "海南", "海南省", "四川", "四川省", "贵州", "贵州省", "云南", "云南省", "陕西", "陕西省",
        "甘肃", "甘肃省", "青海", "青海省", "台湾省",
        "内蒙古", "内蒙古自治区", "广西", "广西壮族自治区", "西藏", "西藏自治区",
        "宁夏", "宁夏回族自治区", "新疆", "新疆维吾尔自治区",
        "香港特别行政区", "澳门特别行政区",
        "guangdong", "zhejiang", "jiangsu", "sichuan", "shandong", "fujian", "hubei", "hunan",
        "henan", "hebei", "liaoning", "shaanxi", "anhui", "jiangxi", "yunnan", "guizhou", "hainan",
    ]

    private static let usAndMajorAdminRegions: Set<String> = [
        // 美国 50 州 + DC 全称与 2 字母缩写
        "alabama", "alaska", "arizona", "arkansas", "california", "colorado", "connecticut", "delaware",
        "florida", "georgia", "hawaii", "idaho", "illinois", "indiana", "iowa", "kansas", "kentucky",
        "louisiana", "maine", "maryland", "massachusetts", "michigan", "minnesota", "mississippi",
        "missouri", "montana", "nebraska", "nevada", "new hampshire", "new jersey", "new mexico",
        "new york", "north carolina", "north dakota", "ohio", "oklahoma", "oregon", "pennsylvania",
        "rhode island", "south carolina", "south dakota", "tennessee", "texas", "utah", "vermont",
        "virginia", "washington", "west virginia", "wisconsin", "wyoming", "district of columbia",
        "al", "ak", "az", "ar", "ca", "co", "ct", "de", "fl", "ga", "hi", "id", "il", "in", "ia",
        "ks", "ky", "la", "me", "md", "ma", "mi", "mn", "ms", "mo", "mt", "ne", "nv", "nh", "nj",
        "nm", "ny", "nc", "nd", "oh", "ok", "or", "pa", "ri", "sc", "sd", "tn", "tx", "ut", "vt",
        "va", "wa", "wv", "wi", "wy", "dc",
        // 加拿大 / 澳大利亚 / 日本主要一级行政区
        "ontario", "quebec", "british columbia", "alberta", "manitoba", "nova scotia",
        "new south wales", "victoria", "queensland", "western australia", "south australia",
        "tokyo", "osaka", "kyoto", "hokkaido", "kanagawa", "aichi", "fukuoka",
        "东京", "东京都", "大阪", "大阪府", "京都", "京都府", "北海道", "加利福尼亚", "加利福尼亚州", "加州",
        "纽约州", "德克萨斯", "德克萨斯州", "德州", "华盛顿州", "佛罗里达", "佛罗里达州",
    ]

    private static let majorCities: Set<String> = [
        // 中国主要地级市与直辖市
        "深圳", "深圳市", "广州", "广州市", "杭州", "杭州市", "南京", "南京市", "苏州", "苏州市",
        "成都", "成都市", "武汉", "武汉市", "西安", "西安市", "长沙", "长沙市", "郑州", "郑州市",
        "青岛", "青岛市", "大连", "大连市", "宁波", "宁波市", "厦门", "厦门市", "福州", "福州市",
        "合肥", "合肥市", "济南", "济南市", "沈阳", "沈阳市", "哈尔滨", "哈尔滨市", "长春", "长春市",
        "昆明", "昆明市", "贵阳", "贵阳市", "南宁", "南宁市", "海口", "海口市", "三亚", "三亚市",
        "无锡", "无锡市", "佛山", "佛山市", "东莞", "东莞市", "珠海", "珠海市", "中山", "中山市",
        "惠州", "惠州市", "常州", "常州市", "温州", "温州市", "嘉兴", "嘉兴市", "绍兴", "绍兴市",
        "泉州", "泉州市", "南昌", "南昌市", "太原", "太原市", "石家庄", "石家庄市", "兰州", "兰州市",
        "乌鲁木齐", "拉萨", "银川", "西宁", "呼和浩特", "台北", "台北市", "高雄", "高雄市",
        // 全球主要城市（中英文）
        "beijing", "shanghai", "shenzhen", "guangzhou", "hangzhou", "chengdu", "nanjing", "wuhan", "xian", "suzhou", "chongqing", "tianjin",
        "san francisco", "los angeles", "new york city", "nyc", "seattle", "chicago", "boston", "austin",
        "san jose", "san diego", "dallas", "houston", "miami", "atlanta", "denver", "phoenix", "portland",
        "mountain view", "cupertino", "palo alto", "menlo park", "sunnyvale", "redmond", "bellevue",
        "london", "manchester", "edinburgh", "paris", "lyon", "berlin", "munich", "frankfurt", "hamburg",
        "amsterdam", "zurich", "geneva", "madrid", "barcelona", "rome", "milan", "vienna", "dublin",
        "stockholm", "oslo", "copenhagen", "helsinki", "prague", "warsaw", "moscow",
        "seoul", "busan", "taipei", "bangkok", "kuala lumpur", "jakarta", "manila", "ho chi minh city", "hanoi",
        "mumbai", "delhi", "new delhi", "bengaluru", "bangalore", "hyderabad",
        "sydney", "melbourne", "brisbane", "perth", "auckland", "toronto", "vancouver", "montreal", "ottawa",
        "dubai", "abu dhabi", "tel aviv", "cairo", "johannesburg", "sao paulo", "mexico city", "buenos aires",
        "旧金山", "三藩市", "洛杉矶", "纽约", "西雅图", "芝加哥", "波士顿", "伦敦", "巴黎", "柏林",
        "慕尼黑", "阿姆斯特丹", "苏黎世", "首尔", "新加坡市", "悉尼", "墨尔本", "多伦多", "温哥华", "迪拜",
    ]

    /// 全部宏观地名集合（国家 + 州省 + 主要城市）。
    private static let allMacroRegions: Set<String> = countriesAndContinents
        .union(chinaProvinces)
        .union(usAndMajorAdminRegions)
        .union(majorCities)

    // MARK: - 细粒度住址正则（中英文）

    private static let chineseFineAddressPatterns: [NSRegularExpression] = {
        let patterns = [
            // 省/市/区/县 + 道路 + 门牌号 + 可选楼栋室号
            #"(?:[\u4E00-\u9FA5]{2,8}(?:省|市|自治区|特别行政区))?(?:[\u4E00-\u9FA5]{2,8}(?:市|区|县|旗|镇|乡|街道)){0,3}[\u4E00-\u9FA5A-Za-z0-9]{1,18}(?:大道|大街|路|街|道|巷|弄|胡同|里)\s*\d{1,5}\s*(?:号|弄)(?:[\u4E00-\u9FA5A-Za-z0-9\-\s]{0,28}(?:栋|幢|座|号楼|楼|单元|层|室|房|户|号))?"#,
            // 小区/大厦/花园/广场 + 栋/座/室
            #"(?:[\u4E00-\u9FA5]{2,8}(?:省|市|区|县)){0,3}[\u4E00-\u9FA5A-Za-z0-9]{2,18}(?:小区|花园|大厦|广场|公寓|中心|园区|家园|新村|雅苑|公馆)\s*[A-Za-z0-9一二三四五六七八九十\-]{1,8}\s*(?:栋|幢|座|号楼|期|区|单元)(?:[\u4E00-\u9FA5A-Za-z0-9\-\s]{0,16}(?:单元|层|楼|室|房|号))?"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
    }()

    private static let englishFineAddressRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b\d{1,6}\s+[A-Za-z0-9][A-Za-z0-9\.\-\s]{1,36}\b(?:St|Street|Ave|Avenue|Rd|Road|Blvd|Boulevard|Ln|Lane|Dr|Drive|Way|Ct|Court|Pl|Place|Pkwy|Parkway|Hwy|Highway|Loop|Cir|Circle|Ter|Terrace|Sq|Square)\.?(?:,\s*(?:Apt|Suite|Ste|Unit|Floor|Fl|#)\s*[A-Za-z0-9\-]+)?(?:,\s*[A-Za-z\s]{2,28})?(?:,\s*[A-Z]{2}\s+\d{5}(?:-\d{4})?)?"#,
        options: [.caseInsensitive]
    )

    private static let zipCodeWithContextRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b[A-Z]{2}\s+\d{5}(?:-\d{4})?\b"#,
        options: []
    )

    // MARK: - 分类接口

    /// 判断一段完整文本（或单个候选地名）所属地理粒度。
    public static func classify(
        _ candidate: String,
        in fullContext: String? = nil,
        governingLabelPolicy: LabelPolicy = .unknown
    ) -> GeoGranularity {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .macroRegion }

        // 1. 候选自身命中细粒度住址语法或 NSDataDetector 街道组件 → 必为 fineAddress。
        if containsFineAddressSyntax(trimmed) || hasStreetComponentViaDataDetector(trimmed) {
            return .fineAddress
        }

        // 2. 明确属于敏感地址字段（如「收货地址」「详细地址」），且不是纯国家/州/城市字段 → 升级为 fineAddress。
        if case .sensitive(.address) = governingLabelPolicy {
            // 若该地址字段里仅填了一个孤立国家名（极少见），仍尊重宏观地名保护；否则整体视为细粒度住址。
            if !isPureMacroRegion(trimmed) || trimmed.count >= 10 {
                return .fineAddress
            }
        }

        // 3. 命中宏观地名库（国家 / 州 / 省 / 主要城市）→ 归类 macroRegion（默认不打码）。
        if isPureMacroRegion(trimmed) {
            return .macroRegion
        }

        // 4. 若提供了完整句上下文，且该候选位于某条细粒度住址内部（例如 "Mountain View, CA 94043" 紧跟街道门牌），则归为 fineAddress。
        if let fullContext, !fullContext.isEmpty {
            let fineRanges = findFineAddressRanges(in: fullContext)
            if let candRange = fullContext.range(of: trimmed),
               fineRanges.contains(where: { $0.lowerBound <= candRange.lowerBound && $0.upperBound >= candRange.upperBound })
            {
                return .fineAddress
            }
        }

        // 5. 其余未知地名（商圈、地标、建筑名等）归为 poi（建议项，不默认强打）。
        return .poi
    }

    /// 检查文本是否为纯宏观地名（支持 "United States"、"广东省"、"China / USA"、"San Francisco, CA" 等组合）。
    public static func isPureMacroRegion(_ raw: String) -> Bool {
        let normalized = normalizeGeoText(raw)
        guard !normalized.isEmpty else { return false }
        if allMacroRegions.contains(normalized) {
            return true
        }
        // 支持 "San Francisco, CA" 或 "中国 广东省 深圳市" 这类纯宏观行政区划串联（不含街道门牌数字）。
        if !normalized.contains(where: \.isNumber) {
            let parts = normalized
                .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "/" || $0 == "·" || $0 == "-" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if parts.count >= 2, parts.allSatisfy({ allMacroRegions.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// 在整段文本（如跨行缝合后的 `StitchedTextSpan.logicalText`）中提取全部细粒度完整住址区间。
    public static func findFineAddressRanges(in text: String) -> [Range<String.Index>] {
        guard text.count >= 4 else { return [] }
        var ranges: [Range<String.Index>] = []
        let fullNSRange = NSRange(text.startIndex ..< text.endIndex, in: text)

        for regex in chineseFineAddressPatterns {
            for match in regex.matches(in: text, options: [], range: fullNSRange) {
                if let range = Range(match.range, in: text), !range.isEmpty {
                    ranges.append(range)
                }
            }
        }

        if let enRegex = englishFineAddressRegex {
            for match in enRegex.matches(in: text, options: [], range: fullNSRange) {
                if let range = Range(match.range, in: text), !range.isEmpty {
                    ranges.append(range)
                }
            }
        }

        // 补充 NSDataDetector(.address) 且必须包含 `.street` 字段的精确命中。
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue) {
            for match in detector.matches(in: text, options: [], range: fullNSRange) {
                guard let components = match.addressComponents,
                      let street = components[.street],
                      !street.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let range = Range(match.range, in: text),
                      !range.isEmpty
                else {
                    continue
                }
                ranges.append(range)
            }
        }

        return mergeOverlappingRanges(ranges)
    }

    /// 快速检查是否包含中英文细粒度住址语法特征。
    public static func containsFineAddressSyntax(_ text: String) -> Bool {
        let fullNSRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        for regex in chineseFineAddressPatterns {
            if regex.firstMatch(in: text, options: [], range: fullNSRange) != nil {
                return true
            }
        }
        if let enRegex = englishFineAddressRegex,
           enRegex.firstMatch(in: text, options: [], range: fullNSRange) != nil
        {
            return true
        }
        if let zipRegex = zipCodeWithContextRegex,
           zipRegex.firstMatch(in: text, options: [], range: fullNSRange) != nil,
           text.contains(where: \.isNumber)
        {
            return true
        }
        return false
    }

    private static func hasStreetComponentViaDataDetector(_ text: String) -> Bool {
        guard text.count >= 6,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue)
        else {
            return false
        }
        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: nsRange) {
            if let street = match.addressComponents?[.street],
               !street.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return true
            }
        }
        return false
    }

    private static func normalizeGeoText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    private static func mergeOverlappingRanges(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound > rhs.upperBound
        }
        var merged: [Range<String.Index>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound ..< max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
