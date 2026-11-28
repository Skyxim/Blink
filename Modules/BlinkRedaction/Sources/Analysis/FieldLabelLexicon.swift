import Foundation
import BlinkCore

/// 字段标签策略分类（内容分析层专用，绝不耦合进底层纯空间图）。
public enum LabelPolicy: Sendable, Hashable {
    /// 命中敏感字段锚定词表，可作为强语境或结构直驱依据。
    case sensitive(SensitiveCategory)
    /// 明确非敏感字段（国家/州/城市/性别/部门/状态等），默认不触发打码且抑制同类误报。
    case nonSensitive
    /// 命中排除表（如 `IP地址`、`邮件主题`、`订单号`），取消按字面关键词推断类别；可选指定改道类别。
    case excluded(redirectCategory: SensitiveCategory?, suppressesBankCard: Bool)
    /// 普通或未知标签，交由正文特征或 AI 裁决。
    case unknown
}

/// 锚定式字段标签词表：
/// 以「排除表 → 非敏感表 → 锚定敏感表」三级精准匹配取代旧版 `normalized.contains(keyword)` 子串误杀。
public enum FieldLabelLexicon {
    private struct SensitiveAnchorRule: Sendable {
        let category: SensitiveCategory
        let exact: Set<String>
        let baseKeywords: [String]
        let allowedPrefixes: [String]
        let allowedSuffixes: [String]
    }

    // MARK: - 1. 排除表（精确匹配归一化标签）

    private static let excludedToInternalHost: Set<String> = [
        "ip地址", "ip", "ipaddress", "ipv4", "ipv6", "mac地址", "macaddress",
        "服务器地址", "serveraddress", "主机地址", "hostaddress", "内网地址", "内网ip",
        "网址", "网站地址", "url", "uri", "接口地址", "端点地址", "endpoint", "baseurl",
    ]

    private static let excludedSuppressingBankCard: Set<String> = [
        "订单号", "订单编号", "运单号", "快递单号", "物流单号", "流水号", "交易号", "交易单号",
        "商户单号", "业务单号", "工单号", "发票代码", "批次号", "序列号", "设备编号",
        "orderid", "orderno", "ordernumber", "trackingno", "trackingnumber",
        "transactionid", "txid", "serialno", "serialnumber", "batchno", "invoiceno",
    ]

    private static let excludedNeutral: Set<String> = [
        "邮件主题", "邮件标题", "emailsubject", "subject",
        "手机型号", "设备型号", "phonemodel", "devicemodel", "model",
        "电话会议", "会议室", "conference",
        "用户名", "username", "userid", "账号状态", "accountstatus",
        "token数", "tokensused", "tokenusage", "totaltokens", "prompttokens", "completiontokens",
        "地址类型", "addresstype", "卡类型", "cardtype", "证件类型", "idtype",
        "密码强度", "passwordstrength", "姓名拼音",
    ]

    // MARK: - 2. 非敏感表（精确匹配归一化标签）

    private static let nonSensitiveLabels: Set<String> = [
        "国家", "国家地区", "地区", "区域", "省份", "省", "州", "州省", "省市", "城市", "市", "区县",
        "国籍", "民族", "时区", "语言", "性别", "年龄", "部门", "团队", "职位", "岗位", "职级", "头衔",
        "状态", "类型", "分类", "来源", "渠道", "版本", "环境", "创建时间", "更新时间", "修改时间", "日期", "时间",
        "备注", "说明", "描述", "简介", "标签", "进度", "优先级", "结果", "原因",
        "开户行", "所属银行", "银行名称", "支付方式", "币种", "单位",
        "country", "countryregion", "region", "state", "province", "stateprovince", "city",
        "nationality", "timezone", "language", "locale", "gender", "sex", "age",
        "department", "team", "title", "jobtitle", "role", "position",
        "status", "type", "category", "source", "channel", "version", "environment",
        "createdat", "updatedat", "date", "time", "timestamp",
        "note", "notes", "remark", "description", "summary", "tag", "tags", "priority",
        "bank", "bankname", "paymentmethod", "currency",
    ]

    // MARK: - 3. 锚定敏感表（完全匹配，或仅允许合法前后缀）

    private static let sensitiveRules: [SensitiveAnchorRule] = [
        SensitiveAnchorRule(
            category: .credential,
            exact: [
                "密码", "口令", "密钥", "私钥", "公钥", "令牌", "凭证", "授权码", "验证码", "动态码", "安全码",
                "password", "passwd", "pwd", "secret", "secretkey", "apikey", "accesskey",
                "accesssecret", "privatekey", "passphrase", "credential", "token", "accesstoken",
                "refreshtoken", "bearertoken", "authcode", "verificationcode", "otp", "pin",
            ],
            baseKeywords: ["密码", "密钥", "私钥", "令牌", "口令", "验证码", "password", "secret", "apikey", "accesskey", "privatekey"],
            allowedPrefixes: ["登录", "交易", "支付", "初始", "临时", "管理", "root", "admin", "api", "client", "app", "db", "database", "ssh", "wifi"],
            allowedSuffixes: ["码", "串", "值", "key", "token", "secret"]
        ),
        SensitiveAnchorRule(
            category: .idNumber,
            exact: [
                "身份证", "身份证号", "身份证号码", "证件号", "证件号码", "护照号", "护照号码", "社保号", "税号", "纳税人识别号",
                "idcard", "idnumber", "idno", "ssn", "socialsecuritynumber", "passport", "passportno", "passportnumber", "taxid", "tin",
            ],
            baseKeywords: ["身份证", "证件号", "护照号", "社保号", "税号", "idcard", "idnumber", "passport", "ssn"],
            allowedPrefixes: ["居民", "个人", "法人", "员工", "个人"],
            allowedSuffixes: ["号", "号码", "no", "number"]
        ),
        SensitiveAnchorRule(
            category: .financial,
            exact: [
                "银行卡", "银行卡号", "卡号", "开户行账号", "收款账号", "付款账号", "银行账号", "对公账号",
                "薪资", "工资", "月薪", "年薪", "基本工资", "实发工资", "实发", "应发", "奖金", "年终奖", "余额", "账户余额", "可用余额",
                "bankcard", "cardnumber", "cardno", "bankaccount", "accountnumber", "accountno", "iban", "routingnumber",
                "salary", "monthlysalary", "annualsalary", "payroll", "compensation", "bonus", "balance", "netpay",
            ],
            baseKeywords: ["银行卡", "卡号", "薪资", "工资", "月薪", "年薪", "余额", "salary", "payroll", "balance", "cardnumber", "bankaccount"],
            allowedPrefixes: ["收款", "付款", "结算", "个人", "基本", "税前", "税后", "实发", "应发", "账户", "可用", "monthly", "annual", "base", "net", "gross"],
            allowedSuffixes: ["号", "号码", "金额", "数额", "no", "number"]
        ),
        SensitiveAnchorRule(
            category: .phone,
            exact: [
                "手机", "手机号", "手机号码", "电话", "电话号码", "联系电话", "联系方式", "移动电话", "座机", "固定电话", "热线",
                "phone", "phonenumber", "phoneno", "mobile", "mobileno", "mobilenumber", "tel", "telephone", "cell", "cellphone",
            ],
            baseKeywords: ["手机", "电话", "phone", "mobile", "telephone", "tel"],
            allowedPrefixes: ["联系", "移动", "固定", "办公", "家庭", "应急", "紧急", "预留", "收货", "contact", "work", "home", "office", "emergency"],
            allowedSuffixes: ["号", "号码", "no", "number"]
        ),
        SensitiveAnchorRule(
            category: .email,
            exact: [
                "邮箱", "电子邮箱", "邮箱地址", "邮件地址", "联系邮箱", "工作邮箱", "个人邮箱",
                "email", "emailaddress", "mail", "mailaddress", "workemail", "personalemail",
            ],
            baseKeywords: ["邮箱", "email", "mailaddress"],
            allowedPrefixes: ["电子", "联系", "工作", "个人", "企业", "公司", "注册", "绑定", "work", "personal", "contact", "company"],
            allowedSuffixes: ["地址", "账号", "address"]
        ),
        SensitiveAnchorRule(
            category: .address,
            exact: [
                "地址", "住址", "详细地址", "收货地址", "收件地址", "寄件地址", "家庭地址", "家庭住址",
                "居住地址", "联系地址", "通讯地址", "办公地址", "公司地址", "户籍地址", "注册地址", "邮编", "邮政编码",
                "address", "street", "streetaddress", "addressline1", "addressline2",
                "homeaddress", "shippingaddress", "billingaddress", "mailingaddress", "zip", "zipcode", "postalcode",
            ],
            baseKeywords: ["地址", "住址", "address", "street"],
            allowedPrefixes: ["详细", "收货", "收件", "寄件", "家庭", "居住", "联系", "通讯", "办公", "公司", "户籍", "注册", "shipping", "billing", "home", "mailing", "street", "residential"],
            allowedSuffixes: ["1", "2", "详情", "信息", "line1", "line2"]
        ),
        SensitiveAnchorRule(
            category: .personName,
            exact: [
                "姓名", "名字", "真实姓名", "员工姓名", "客户姓名", "联系人", "紧急联系人", "收货人", "收件人",
                "寄件人", "收款人", "付款人", "持卡人", "开户名", "户名", "法人", "法人代表", "负责人", "经办人", "申请人", "审批人",
                "name", "fullname", "firstname", "lastname", "givenname", "familyname", "surname", "middlename",
                "contact", "contactname", "recipient", "accountholder", "cardholder", "beneficiary", "applicant", "owner",
            ],
            baseKeywords: ["姓名", "联系人", "收货人", "收件人", "收款人", "持卡人", "开户名", "fullname", "firstname", "lastname", "contactname", "recipient"],
            allowedPrefixes: ["真实", "员工", "客户", "用户", "会员", "紧急", "法定", "账户", "customer", "employee", "member", "emergency"],
            allowedSuffixes: ["姓名", "name"]
        ),
    ]

    // MARK: - 4. 通用表单/界面标签词表（仅用于计算节点是否为标签，不含敏感语义）

    private static let generalFormLabels: Set<String> = [
        "工号", "员工编号", "编号", "序号", "项目", "名称", "标题", "数量", "单价", "总价", "合计", "小计",
        "税率", "折扣", "运费", "实付", "应付", "规格", "型号", "颜色", "尺码", "品牌", "厂商",
        "wi-fi", "wifi", "蓝牙", "bluetooth", "网络", "代理", "vpn", "设备名称", "计算机名", "主机名", "端口", "协议",
        "公司", "公司名称", "单位", "工作单位", "组织", "机构", "群名", "群名称", "昵称", "备注名", "微信号", "qq", "qq号",
        "id", "code", "no", "item", "qty", "quantity", "price", "total", "subtotal", "amount", "fee", "tax",
        "company", "organization", "org", "employer", "nickname", "handle", "host", "hostname", "port", "protocol",
        "device", "devicename", "account", "profile", "plan", "tier", "quota", "usage", "limit",
    ]

    /// 归一化标签文本：移除首尾空白、尾部冒号、必填星号 `*`、括号选填标记及内部空白和连接符。
    public static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(":") || s.hasSuffix("：") || s.hasSuffix("*") || s.hasSuffix("＊") {
            s.removeLast()
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 去掉诸如 "（选填）" "(Optional)" 后缀。
        for suffix in ["（选填）", "(选填)", "（必填）", "(必填)", "(optional)", "(required)"] {
            if s.lowercased().hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s.lowercased()
            .replacingOccurrences(of: #"[\s\-_/·•\.()（）]+"#, with: "", options: .regularExpression)
    }

    /// 根据归一化标签评估其业务策略（排除表 → 非敏感表 → 锚定敏感表 → 未知）。
    public static func evaluatePolicy(for rawLabel: String) -> LabelPolicy {
        let normalized = normalize(rawLabel)
        guard !normalized.isEmpty else { return .unknown }

        if excludedToInternalHost.contains(normalized) {
            return .excluded(redirectCategory: .internalHost, suppressesBankCard: false)
        }
        if excludedSuppressingBankCard.contains(normalized) {
            return .excluded(redirectCategory: nil, suppressesBankCard: true)
        }
        if excludedNeutral.contains(normalized) {
            return .excluded(redirectCategory: nil, suppressesBankCard: false)
        }
        if nonSensitiveLabels.contains(normalized) {
            return .nonSensitive
        }

        for rule in sensitiveRules {
            if rule.exact.contains(normalized) {
                return .sensitive(rule.category)
            }
            if matchesAnchored(normalized, rule: rule) {
                return .sensitive(rule.category)
            }
        }

        return .unknown
    }

    /// 判断文本是否命中常见字段/表单标签词表（不限于敏感字段，用于识别并保护任意字段标题）。
    public static func isKnownFieldLabel(_ raw: String) -> Bool {
        let normalized = normalize(raw)
        guard !normalized.isEmpty, normalized.count <= 24 else { return false }
        if generalFormLabels.contains(normalized)
            || nonSensitiveLabels.contains(normalized)
            || excludedToInternalHost.contains(normalized)
            || excludedSuppressingBankCard.contains(normalized)
            || excludedNeutral.contains(normalized)
        {
            return true
        }
        if case .sensitive = evaluatePolicy(for: raw) {
            return true
        }
        return false
    }

    /// 银行卡 / 银行账号类字段标签关键词（用于将 `.financial` 细分到「银行卡号」与「薪资与账户金额」独立开关）。
    private static let bankCardLabelKeywords: [String] = [
        "银行卡", "卡号", "银行账号", "开户行账号", "收款账号", "付款账号", "对公账号",
        "bankcard", "cardnumber", "cardno", "bankaccount", "accountnumber", "accountno", "iban", "routingnumber",
    ]

    /// 检查指定标签与敏感类别在当前配置下是否启用（支持将 `.financial` 细分为银行卡与薪资金额，并将人名/地址/组织解耦为独立开关）。
    public static func isFieldEnabled(
        for rawLabel: String,
        category: SensitiveCategory,
        in config: RedactionConfig
    ) -> Bool {
        if category == .financial {
            let norm = normalize(rawLabel)
            let isCardLabel = bankCardLabelKeywords.contains(where: { norm.contains($0) })
            return isCardLabel ? config.detectBankCards : config.detectFinancialAmounts
        }
        return isCategoryEnabled(category, in: config)
    }

    /// 检查敏感类别在当前配置下是否启用（人名、详细地址、组织机构与公私网 IP 均拥有独立开关）。
    public static func isCategoryEnabled(_ category: SensitiveCategory, in config: RedactionConfig) -> Bool {
        switch category {
        case .credential: config.detectCredentials
        case .idNumber: config.detectIDNumbers
        case .financial: config.detectBankCards || config.detectFinancialAmounts
        case .phone: config.detectPhones
        case .email: config.detectEmails
        case .internalHost: config.detectAnyIPAddress || config.detectMACAddresses || config.detectURLs
        case .face: config.detectFaces
        case .barcode: config.detectBarcodes
        case .personName: config.detectPersonNames
        case .address: config.detectAddresses
        case .organization: config.detectOrganizations
        case .custom: true
        }
    }

    private static func matchesAnchored(_ normalized: String, rule: SensitiveAnchorRule) -> Bool {
        for base in rule.baseKeywords {
            if normalized == base { return true }
            for prefix in rule.allowedPrefixes {
                if normalized == prefix + base {
                    return true
                }
            }
            for suffix in rule.allowedSuffixes {
                if normalized == base + suffix {
                    return true
                }
            }
        }
        return false
    }
}
