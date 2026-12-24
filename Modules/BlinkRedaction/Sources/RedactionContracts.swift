import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 敏感级别

/// 敏感信息优先级，用于重叠合并与高敏占位策略。
public enum SensitivityLevel: Int, Sendable, Comparable, Hashable {
    case low = 1
    case medium = 2
    case high = 3

    public static func < (lhs: SensitivityLevel, rhs: SensitivityLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public extension SensitiveCategory {
    /// 当前类别对应的默认敏感级别。
    var sensitivityLevel: SensitivityLevel {
        switch self {
        case .credential, .idNumber, .financial:
            .high
        case .face, .barcode, .phone, .email, .personName, .address:
            .medium
        case .internalHost, .organization, .custom:
            .low
        }
    }
}

// MARK: - OCR 契约

/// 单行 OCR 识别结果。`bounds` 与 `pixelRects(for:)` 均为整张定格图的规范 `PixelRect`（已含 `cropRect` 偏移）。
public struct OCRLine: Sendable, Hashable {
    public let index: Int
    public let text: String
    public let bounds: PixelRect
    /// Vision 原生标题标记（macOS 26+ `RecognizedTextObservation.isTitle`）。
    public let isTitle: Bool
    /// Vision 原生换行延续提示（macOS 26+ `RecognizedTextObservation.shouldWrapToNextLine`）。
    public let shouldWrapToNextLine: Bool?

    /// 内部词级坐标定位闭包（由 Vision 识别结果提供，测试构造行时为 `nil` 并自动退回比例估算）。
    private let rangeLocator: (@Sendable (Range<String.Index>) -> [PixelRect])?

    public init(
        index: Int,
        text: String,
        bounds: PixelRect,
        isTitle: Bool = false,
        shouldWrapToNextLine: Bool? = nil
    ) {
        self.index = index
        self.text = text
        self.bounds = bounds
        self.isTitle = isTitle
        self.shouldWrapToNextLine = shouldWrapToNextLine
        rangeLocator = nil
    }

    init(
        index: Int,
        text: String,
        bounds: PixelRect,
        isTitle: Bool = false,
        shouldWrapToNextLine: Bool? = nil,
        rangeLocator: (@Sendable (Range<String.Index>) -> [PixelRect])?
    ) {
        self.index = index
        self.text = text
        self.bounds = bounds
        self.isTitle = isTitle
        self.shouldWrapToNextLine = shouldWrapToNextLine
        self.rangeLocator = rangeLocator
    }

    /// 返回给定字符范围在整张定格图上的规范像素区域列表。
    public func pixelRects(for range: Range<String.Index>) -> [PixelRect] {
        guard !text.isEmpty,
              !range.isEmpty,
              range.lowerBound >= text.startIndex,
              range.upperBound <= text.endIndex
        else {
            return []
        }

        if let rangeLocator {
            let located = rangeLocator(range).filter { !$0.isEmpty }
            if !located.isEmpty {
                return located
            }
        }

        return estimatedPixelRects(for: range)
    }

    /// 按字符位置线性比例估算子串在行包围盒内的像素区域，用于测试构造行或 Vision 返回空包围盒时的兜底。
    private func estimatedPixelRects(for range: Range<String.Index>) -> [PixelRect] {
        let totalCount = text.count
        guard totalCount > 0, !bounds.isEmpty else {
            return []
        }

        var lower = min(max(range.lowerBound, text.startIndex), text.endIndex)
        var upper = min(max(range.upperBound, text.startIndex), text.endIndex)
        while lower > text.startIndex, lower.samePosition(in: text) == nil {
            lower = text.unicodeScalars.index(before: lower)
        }
        while upper < text.endIndex, upper.samePosition(in: text) == nil {
            upper = text.unicodeScalars.index(after: upper)
        }
        guard lower < upper else {
            return []
        }

        let startOffset = text.distance(from: text.startIndex, to: lower)
        let endOffset = text.distance(from: text.startIndex, to: upper)
        guard endOffset > startOffset else {
            return []
        }

        let startRatio = CGFloat(startOffset) / CGFloat(totalCount)
        let endRatio = CGFloat(endOffset) / CGFloat(totalCount)
        let x = bounds.rect.minX + bounds.rect.width * startRatio
        let width = max(1, bounds.rect.width * (endRatio - startRatio))
        return [PixelRect(x: x, y: bounds.rect.minY, width: width, height: bounds.rect.height)]
    }

    public static func == (lhs: OCRLine, rhs: OCRLine) -> Bool {
        lhs.index == rhs.index
            && lhs.text == rhs.text
            && lhs.bounds == rhs.bounds
            && lhs.isTitle == rhs.isTitle
            && lhs.shouldWrapToNextLine == rhs.shouldWrapToNextLine
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(index)
        hasher.combine(text)
        hasher.combine(bounds)
        hasher.combine(isTitle)
        hasher.combine(shouldWrapToNextLine)
    }
}

/// 可独立选择的 OCR 文本块；`bounds` 为整张定格图上的规范像素区域。
public struct OCRTextBlock: Sendable, Hashable, Identifiable {
    public let id: Int
    public let index: Int
    public let text: String
    public let lineIndices: [Int]
    public let bounds: PixelRect

    public init(
        id: Int,
        index: Int,
        text: String,
        lineIndices: [Int],
        bounds: PixelRect
    ) {
        self.id = id
        self.index = index
        self.text = text
        self.lineIndices = lineIndices
        self.bounds = bounds
    }
}

/// 整次 OCR 识别输出。
public struct OCRResult: Sendable, Hashable {
    public let imageSize: CGSize
    public let lines: [OCRLine]

    public init(imageSize: CGSize, lines: [OCRLine]) {
        self.imageSize = imageSize
        self.lines = lines
    }

    /// OCR 文本块列表：当前每个识别行对应一个可独立选择、复制的块。
    public var blocks: [OCRTextBlock] {
        lines.map { line in
            OCRTextBlock(
                id: line.index,
                index: line.index,
                text: line.text,
                lineIndices: [line.index],
                bounds: line.bounds
            )
        }
    }

    /// 按阅读顺序拼接后的纯文本，供一键复制与文本校对使用。
    public var plainText: String {
        lines.map(\.text).joined(separator: "\n")
    }
}

// MARK: - 打码配置与内置预设

/// 打码管线配置，控制各快速通道检测开关、自定义规则、语义 AI 开关及 OCR 语言。
public struct RedactionConfig: Sendable, Hashable, Codable {
    public var detectFaces: Bool
    public var detectBarcodes: Bool
    public var detectPhones: Bool
    public var detectEmails: Bool
    public var detectIDNumbers: Bool
    public var detectPersonNames: Bool
    public var detectAddresses: Bool
    public var detectOrganizations: Bool
    public var detectBankCards: Bool
    public var detectFinancialAmounts: Bool
    public var detectLicensePlates: Bool
    /// 公网 IPv4 / IPv6 检测开关（默认开启）。
    public var detectPublicIPAddresses: Bool
    /// 内网 / 私有 IPv4 / IPv6 检测开关（默认关闭）。
    public var detectPrivateIPAddresses: Bool
    /// 网卡 MAC 地址检测开关（默认关闭）。
    public var detectMACAddresses: Bool
    /// 网址与链接（HTTP/HTTPS）检测开关（默认关闭）。
    public var detectURLs: Bool
    public var detectCredentials: Bool
    /// IP 地址建议默认是否启用。
    public var enableIPByDefault: Bool
    /// 用户自定义敏感关键词（大小写与全半角不敏感）。
    public var customKeywords: [String]
    /// 用户自定义正则表达式列表（非法正则安全忽略并上报降级事件）。
    public var customRegexPatterns: [String]
    /// 是否启用 macOS 内置 NaturalLanguage 命名实体识别（与人名/地址/组织开关协同工作）。
    public var enableNaturalLanguageNER: Bool
    /// 是否启用本地语义大模型通道。
    public var enableSemanticAI: Bool
    /// Vision OCR 识别语言优先级列表。
    public var ocrLanguages: [String]
    /// 默认打码遮罩样式（开启 `unifyRedactionStyle` 时作用于全部类型，关闭时作用于中低敏文本）。
    public var defaultTextRedactionStyle: RedactionStyle
    /// 是否将全部敏感类型（含人脸、二维码与高敏凭证/证件/银行卡）统一应用 `defaultTextRedactionStyle`。
    public var unifyRedactionStyle: Bool
    /// 本次请求的 AI 引擎偏好覆盖（由 `AppSettings` 桥接传入；为 `nil` 时交由路由器按其默认配置决策）。
    public var aiEnginePreference: AIEnginePreference?
    /// 本次请求的 OpenAI 兼容端点配置覆盖。
    public var openAICompatible: OpenAICompatibleConfig?
    /// 本次请求的内嵌离线模型配置覆盖。
    public var embeddedModel: EmbeddedModelConfig?
    /// 本次请求的云端 Decisions API 配置覆盖。
    public var decisionsAPI: DecisionsAPIConfig?

    /// 是否至少开启了公网或内网 IP 检测之一。
    public var detectAnyIPAddress: Bool {
        detectPublicIPAddresses || detectPrivateIPAddresses
    }

    public init(
        detectFaces: Bool = true,
        detectBarcodes: Bool = true,
        detectPhones: Bool = true,
        detectEmails: Bool = true,
        detectIDNumbers: Bool = true,
        detectPersonNames: Bool = true,
        detectAddresses: Bool = true,
        detectOrganizations: Bool = true,
        detectBankCards: Bool = true,
        detectFinancialAmounts: Bool = true,
        detectLicensePlates: Bool = true,
        detectPublicIPAddresses: Bool = true,
        detectPrivateIPAddresses: Bool = false,
        detectMACAddresses: Bool = false,
        detectURLs: Bool = false,
        detectCredentials: Bool = true,
        enableIPByDefault: Bool = true,
        customKeywords: [String] = [],
        customRegexPatterns: [String] = [],
        enableNaturalLanguageNER: Bool = true,
        enableSemanticAI: Bool = true,
        ocrLanguages: [String] = ["zh-Hans", "zh-Hant", "en-US"],
        defaultTextRedactionStyle: RedactionStyle = .pixelate,
        unifyRedactionStyle: Bool = true,
        aiEnginePreference: AIEnginePreference? = nil,
        openAICompatible: OpenAICompatibleConfig? = nil,
        embeddedModel: EmbeddedModelConfig? = nil,
        decisionsAPI: DecisionsAPIConfig? = nil
    ) {
        self.detectFaces = detectFaces
        self.detectBarcodes = detectBarcodes
        self.detectPhones = detectPhones
        self.detectEmails = detectEmails
        self.detectIDNumbers = detectIDNumbers
        self.detectPersonNames = detectPersonNames
        self.detectAddresses = detectAddresses
        self.detectOrganizations = detectOrganizations
        self.detectBankCards = detectBankCards
        self.detectFinancialAmounts = detectFinancialAmounts
        self.detectLicensePlates = detectLicensePlates
        self.detectPublicIPAddresses = detectPublicIPAddresses
        self.detectPrivateIPAddresses = detectPrivateIPAddresses
        self.detectMACAddresses = detectMACAddresses
        self.detectURLs = detectURLs
        self.detectCredentials = detectCredentials
        self.enableIPByDefault = enableIPByDefault
        self.customKeywords = customKeywords
        self.customRegexPatterns = customRegexPatterns
        self.enableNaturalLanguageNER = enableNaturalLanguageNER
        self.enableSemanticAI = enableSemanticAI
        self.ocrLanguages = ocrLanguages
        self.defaultTextRedactionStyle = defaultTextRedactionStyle
        self.unifyRedactionStyle = unifyRedactionStyle
        self.aiEnginePreference = aiEnginePreference
        self.openAICompatible = openAICompatible
        self.embeddedModel = embeddedModel
        self.decisionsAPI = decisionsAPI
    }

    public static let `default` = RedactionConfig()

    /// 根据统一风格开关解析指定敏感类别最终使用的遮罩样式。
    public func resolvedStyle(for category: SensitiveCategory) -> RedactionStyle {
        if unifyRedactionStyle {
            return defaultTextRedactionStyle
        }
        switch category {
        case .face:
            return .gaussianBlur
        case .barcode, .credential, .idNumber, .financial:
            return .solidBlock
        case .personName, .address, .phone, .email, .internalHost, .organization, .custom:
            return defaultTextRedactionStyle
        }
    }

    /// 由 `BlinkCore.AppSettings` 便捷构造打码配置，供 `BlinkUI` / `App` 直接桥接。
    public init(settings: AppSettings, ocrLanguages: [String] = ["zh-Hans", "zh-Hant", "en-US"]) {
        let enabledRules = settings.customRules.filter(\.isEnabled)
        let keywords = enabledRules.filter { $0.kind == .keyword }.map(\.pattern)
        let regexes = enabledRules.filter { $0.kind == .regex }.map(\.pattern)
        let fast = settings.fastRedaction
        self.init(
            detectFaces: fast.face,
            detectBarcodes: fast.barcode,
            detectPhones: fast.phone,
            detectEmails: fast.email,
            detectIDNumbers: fast.idNumber,
            detectPersonNames: fast.personName,
            detectAddresses: fast.address,
            detectOrganizations: fast.organization,
            detectBankCards: fast.bankCard,
            detectFinancialAmounts: fast.financialAmount,
            detectLicensePlates: fast.licensePlate,
            detectPublicIPAddresses: fast.publicIP,
            detectPrivateIPAddresses: fast.privateIP,
            detectMACAddresses: fast.macAddress,
            detectURLs: fast.url,
            detectCredentials: fast.credential,
            enableIPByDefault: true,
            customKeywords: keywords,
            customRegexPatterns: regexes,
            enableNaturalLanguageNER: fast.hasAnyEntityDetectionEnabled,
            enableSemanticAI: settings.aiRedactionEnabled,
            ocrLanguages: ocrLanguages,
            defaultTextRedactionStyle: settings.defaultRedactionStyle,
            unifyRedactionStyle: settings.unifyRedactionStyle,
            aiEnginePreference: settings.aiEnginePreference,
            openAICompatible: settings.openAICompatible,
            embeddedModel: settings.embeddedModel,
            decisionsAPI: settings.decisionsAPI
        )
    }

    private enum CodingKeys: String, CodingKey {
        case detectFaces
        case detectBarcodes
        case detectPhones
        case detectEmails
        case detectIDNumbers
        case detectPersonNames
        case detectAddresses
        case detectOrganizations
        case detectBankCards
        case detectFinancialAmounts
        case detectLicensePlates
        case detectPublicIPAddresses
        case detectPrivateIPAddresses
        case detectMACAddresses
        case detectURLs
        case detectCredentials
        case enableIPByDefault
        case customKeywords
        case customRegexPatterns
        case enableNaturalLanguageNER
        case enableSemanticAI
        case ocrLanguages
        case defaultTextRedactionStyle
        case unifyRedactionStyle
        case aiEnginePreference
        case openAICompatible
        case embeddedModel
        case decisionsAPI
        // 兼容旧键
        case detectIPAddresses
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        detectFaces = try container.decodeIfPresent(Bool.self, forKey: .detectFaces) ?? true
        detectBarcodes = try container.decodeIfPresent(Bool.self, forKey: .detectBarcodes) ?? true
        detectPhones = try container.decodeIfPresent(Bool.self, forKey: .detectPhones) ?? true
        detectEmails = try container.decodeIfPresent(Bool.self, forKey: .detectEmails) ?? true
        detectIDNumbers = try container.decodeIfPresent(Bool.self, forKey: .detectIDNumbers) ?? true
        let legacyNER = try container.decodeIfPresent(Bool.self, forKey: .enableNaturalLanguageNER) ?? true
        detectPersonNames = try container.decodeIfPresent(Bool.self, forKey: .detectPersonNames) ?? legacyNER
        detectAddresses = try container.decodeIfPresent(Bool.self, forKey: .detectAddresses) ?? legacyNER
        detectOrganizations = try container.decodeIfPresent(Bool.self, forKey: .detectOrganizations) ?? legacyNER
        detectBankCards = try container.decodeIfPresent(Bool.self, forKey: .detectBankCards) ?? true
        detectFinancialAmounts = try container.decodeIfPresent(Bool.self, forKey: .detectFinancialAmounts) ?? true
        detectLicensePlates = try container.decodeIfPresent(Bool.self, forKey: .detectLicensePlates) ?? true
        let legacyIP = try container.decodeIfPresent(Bool.self, forKey: .detectIPAddresses)
        detectPublicIPAddresses = try container.decodeIfPresent(Bool.self, forKey: .detectPublicIPAddresses) ?? legacyIP ?? true
        detectPrivateIPAddresses = try container.decodeIfPresent(Bool.self, forKey: .detectPrivateIPAddresses) ?? false
        detectMACAddresses = try container.decodeIfPresent(Bool.self, forKey: .detectMACAddresses) ?? false
        detectURLs = try container.decodeIfPresent(Bool.self, forKey: .detectURLs) ?? false
        detectCredentials = try container.decodeIfPresent(Bool.self, forKey: .detectCredentials) ?? true
        enableIPByDefault = try container.decodeIfPresent(Bool.self, forKey: .enableIPByDefault) ?? true
        customKeywords = try container.decodeIfPresent([String].self, forKey: .customKeywords) ?? []
        customRegexPatterns = try container.decodeIfPresent([String].self, forKey: .customRegexPatterns) ?? []
        enableNaturalLanguageNER = legacyNER
        enableSemanticAI = try container.decodeIfPresent(Bool.self, forKey: .enableSemanticAI) ?? true
        ocrLanguages = try container.decodeIfPresent([String].self, forKey: .ocrLanguages) ?? ["zh-Hans", "zh-Hant", "en-US"]
        defaultTextRedactionStyle = try container.decodeIfPresent(RedactionStyle.self, forKey: .defaultTextRedactionStyle) ?? .pixelate
        unifyRedactionStyle = try container.decodeIfPresent(Bool.self, forKey: .unifyRedactionStyle) ?? true
        aiEnginePreference = try container.decodeIfPresent(AIEnginePreference.self, forKey: .aiEnginePreference)
        openAICompatible = try container.decodeIfPresent(OpenAICompatibleConfig.self, forKey: .openAICompatible)
        embeddedModel = try container.decodeIfPresent(EmbeddedModelConfig.self, forKey: .embeddedModel)
        decisionsAPI = try container.decodeIfPresent(DecisionsAPIConfig.self, forKey: .decisionsAPI)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(detectFaces, forKey: .detectFaces)
        try container.encode(detectBarcodes, forKey: .detectBarcodes)
        try container.encode(detectPhones, forKey: .detectPhones)
        try container.encode(detectEmails, forKey: .detectEmails)
        try container.encode(detectIDNumbers, forKey: .detectIDNumbers)
        try container.encode(detectPersonNames, forKey: .detectPersonNames)
        try container.encode(detectAddresses, forKey: .detectAddresses)
        try container.encode(detectOrganizations, forKey: .detectOrganizations)
        try container.encode(detectBankCards, forKey: .detectBankCards)
        try container.encode(detectFinancialAmounts, forKey: .detectFinancialAmounts)
        try container.encode(detectLicensePlates, forKey: .detectLicensePlates)
        try container.encode(detectPublicIPAddresses, forKey: .detectPublicIPAddresses)
        try container.encode(detectPrivateIPAddresses, forKey: .detectPrivateIPAddresses)
        try container.encode(detectMACAddresses, forKey: .detectMACAddresses)
        try container.encode(detectURLs, forKey: .detectURLs)
        try container.encode(detectCredentials, forKey: .detectCredentials)
        try container.encode(enableIPByDefault, forKey: .enableIPByDefault)
        try container.encode(customKeywords, forKey: .customKeywords)
        try container.encode(customRegexPatterns, forKey: .customRegexPatterns)
        try container.encode(enableNaturalLanguageNER, forKey: .enableNaturalLanguageNER)
        try container.encode(enableSemanticAI, forKey: .enableSemanticAI)
        try container.encode(ocrLanguages, forKey: .ocrLanguages)
        try container.encode(defaultTextRedactionStyle, forKey: .defaultTextRedactionStyle)
        try container.encode(unifyRedactionStyle, forKey: .unifyRedactionStyle)
        try container.encodeIfPresent(aiEnginePreference, forKey: .aiEnginePreference)
        try container.encodeIfPresent(openAICompatible, forKey: .openAICompatible)
        try container.encodeIfPresent(embeddedModel, forKey: .embeddedModel)
        try container.encodeIfPresent(decisionsAPI, forKey: .decisionsAPI)
    }
}

/// 内置语义打码 Prompt 预设模板集合。
public enum BuiltInPromptPresets {
    public static let general = PromptPreset(
        id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
        name: "通用隐私",
        body: "识别截图中的个人隐私与敏感信息，包括真实姓名、家庭或办公详细地址、联系方式、证件信息、账号密码、财务金额与账号、以及不应公开的组织或内部信息。",
        categories: [.personName, .address, .phone, .email, .idNumber, .financial, .credential, .organization],
        isBuiltIn: true
    )

    public static let developer = PromptPreset(
        id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!,
        name: "开发者",
        body: "重点识别开发与运维场景敏感信息：API Key、访问令牌、密码与私钥、数据库连接串、内部域名与主机名、内网地址、本地路径中的用户名、内部项目与客户代号。",
        categories: [.credential, .internalHost, .email, .organization, .custom],
        isBuiltIn: true
    )

    public static let chat = PromptPreset(
        id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!,
        name: "聊天记录",
        body: "重点识别聊天对话中的人物姓名、备注昵称、微信号或社交账号、手机号、邮箱、收货地址、公司及群组名称、以及涉及个人隐私的行程与金额。",
        categories: [.personName, .phone, .email, .address, .organization, .financial],
        isBuiltIn: true
    )

    public static let finance = PromptPreset(
        id: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!,
        name: "财务票据",
        body: "重点识别账单、发票、合同与转账记录中的账户姓名、银行卡号、税号、订单号、交易流水号、敏感金额、收付款双方名称与地址。",
        categories: [.financial, .personName, .idNumber, .organization, .address, .phone],
        isBuiltIn: true
    )

    public static let all: [PromptPreset] = [general, developer, chat, finance]
}

// MARK: - 可插拔语义打码引擎契约

public struct EngineID: Sendable, Hashable, Codable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public static let foundationModels = EngineID("apple.foundation-models")
    public static let mlxText = EngineID("mlx.text")
    public static let openAICompatible = EngineID("openai.compatible")
    public static let openAIDecisions = EngineID("openai.decisions")
    public static let geminiDecisions = EngineID("gemini.decisions")
    public static let router = EngineID("blink.semantic-router")
}

public enum EngineAvailability: Sendable, Equatable {
    case available
    case unavailable(reason: String)
}

public struct NumberedLine: Sendable, Hashable {
    public let index: Int
    public let text: String

    public init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

public struct ResolvedPrompt: Sendable, Hashable {
    public let instructions: String
    public let presetBody: String
    public let customDirective: String?

    public init(instructions: String, presetBody: String, customDirective: String? = nil) {
        self.instructions = instructions
        self.presetBody = presetBody
        self.customDirective = customDirective
    }
}

public struct SemanticInput: Sendable, Hashable {
    public let lines: [NumberedLine]
    public let prompt: ResolvedPrompt
    public let enginePreference: AIEnginePreference?
    public let openAIConfig: OpenAICompatibleConfig?
    public let embeddedModelConfig: EmbeddedModelConfig?

    public init(
        lines: [NumberedLine],
        prompt: ResolvedPrompt,
        enginePreference: AIEnginePreference? = nil,
        openAIConfig: OpenAICompatibleConfig? = nil,
        embeddedModelConfig: EmbeddedModelConfig? = nil
    ) {
        self.lines = lines
        self.prompt = prompt
        self.enginePreference = enginePreference
        self.openAIConfig = openAIConfig
        self.embeddedModelConfig = embeddedModelConfig
    }
}

public struct SemanticFinding: Sendable, Hashable {
    public let lineIndex: Int
    public let exactText: String
    public let category: SensitiveCategory
    public let reason: String

    public init(
        lineIndex: Int,
        exactText: String,
        category: SensitiveCategory,
        reason: String
    ) {
        self.lineIndex = lineIndex
        self.exactText = exactText
        self.category = category
        self.reason = reason
    }
}

public protocol SemanticRedactionEngine: Sendable {
    var id: EngineID { get }
    func availability() async -> EngineAvailability
    func prewarm() async
    func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error>
}

// MARK: - 降级原因与事件流契约

/// 结构化降级原因，供 UI 展示明确中文提示并决定是否附带跳转或画布标注。
public enum DegradeReason: Sendable, Hashable, CustomStringConvertible {
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case aiUnavailable(message: String)
    case unsupportedLanguage
    case guardrailSkippedLines(indices: [Int])
    case rateLimitedOrBusy
    case timeout
    case ocrFailed(message: String)
    case customRegexInvalid(pattern: String)
    case semanticError(message: String)

    /// 面向用户的中文提示文案。
    public var localizedMessage: String {
        switch self {
        case .deviceNotEligible:
            return "当前设备或地区暂未开放 Apple 端侧模型接口（常见于国行设备），可切换至内嵌模型或 OpenAI 兼容端点"
        case .appleIntelligenceNotEnabled:
            return "系统未开启 Apple Intelligence，可在系统设置中开启后使用 AI 语义打码"
        case .modelNotReady:
            return "AI 模型准备中，稍后重试"
        case let .aiUnavailable(message):
            return message
        case .unsupportedLanguage:
            return "当前文本语言暂不支持 AI 打码"
        case let .guardrailSkippedLines(indices):
            return "\(indices.count) 行内容被系统安全策略跳过，请人工检查"
        case .rateLimitedOrBusy:
            return "AI 暂时不可用，已仅显示快速通道结果"
        case .timeout:
            return "AI 分析超时，已显示部分结果"
        case let .ocrFailed(message):
            return "文字识别失败：\(message)"
        case let .customRegexInvalid(pattern):
            return "自定义正则表达式无效，已忽略：\(pattern)"
        case let .semanticError(message):
            return "AI 语义分析降级：\(message)"
        }
    }

    /// 面向悬浮工具栏 Toast 的精炼短提示（控制在约 20 字以内）。
    public var shortMessage: String {
        switch self {
        case .deviceNotEligible:
            return "未启用 AI 模型（已使用快速打码）"
        case .appleIntelligenceNotEnabled:
            return "未开启 Apple 智能（已快速打码）"
        case .modelNotReady:
            return "AI 模型准备中"
        case let .aiUnavailable(message):
            if message.contains("尚未下载") {
                return "未下载本地模型（已快速打码）"
            }
            if message.contains("尚未配置") || message.contains("尚未选择") || message.contains("URL 格式无效") {
                return "未配置 AI 端点（已快速打码）"
            }
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.count <= 20 {
                return trimmed
            }
            return "AI 暂不可用（已快速打码）"
        case .unsupportedLanguage:
            return "当前语言暂不支持 AI 打码"
        case let .guardrailSkippedLines(indices):
            return "已跳过 \(indices.count) 行，请人工复核"
        case .rateLimitedOrBusy:
            return "AI 繁忙，已仅使用快速打码"
        case .timeout:
            return "AI 分析超时，已保留当前结果"
        case .ocrFailed:
            return "文字识别失败"
        case .customRegexInvalid:
            return "部分自定义正则无效，已忽略"
        case let .semanticError(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let compact = trimmed.count > 44 ? "\(trimmed.prefix(44))…" : trimmed
                return "AI 降级：\(compact)"
            }
            return "AI 分析降级，已保留当前结果"
        }
    }

    public var description: String {
        localizedMessage
    }
}

// MARK: - 打码管线契约

public struct RedactionRequest: Sendable {
    /// 文档标识，用于按 `(documentID, cropRect, ocrLanguages)` 缓存 OCR 结果。
    public let documentID: UUID
    /// 完整定格图（非裁切图；内部按 `cropRect` 裁切并将所有结果偏移回整图坐标）。
    public let image: CGImage
    /// 当前选区在 `image` 中的规范像素区域。
    public let cropRect: PixelRect
    /// 快速通道、自定义规则、OCR 与语义 AI 开关配置。
    public let config: RedactionConfig
    /// 语义打码预设模板；为 `nil` 时回退到内置通用隐私预设。
    public let preset: PromptPreset?
    /// 用户临时输入的自然语言打码要求（仅对本次生效）。
    public let customDirective: String?
    /// 辅助窗口修改 Prompt 重跑时设为 `true`，跳过快速通道并复用 OCR 缓存。
    public let skipFastChannel: Bool

    public init(
        documentID: UUID = UUID(),
        image: CGImage,
        cropRect: PixelRect,
        config: RedactionConfig = .default,
        preset: PromptPreset? = nil,
        customDirective: String? = nil,
        skipFastChannel: Bool = false
    ) {
        self.documentID = documentID
        self.image = image
        self.cropRect = cropRect
        self.config = config
        self.preset = preset
        self.customDirective = customDirective
        self.skipFastChannel = skipFastChannel
    }
}

public enum RedactionStage: Sendable, Equatable {
    case fast
    case semantic
}

public struct RedactionSummary: Sendable, Equatable {
    public let totalCount: Int
    public let unlocatedCount: Int
    public let durationMilliseconds: Int
    public let skippedLineIndices: [Int]
    public let unlocatedFindings: [SemanticFinding]

    public init(
        totalCount: Int,
        unlocatedCount: Int,
        durationMilliseconds: Int,
        skippedLineIndices: [Int] = [],
        unlocatedFindings: [SemanticFinding] = []
    ) {
        self.totalCount = totalCount
        self.unlocatedCount = unlocatedCount
        self.durationMilliseconds = durationMilliseconds
        self.skippedLineIndices = skippedLineIndices
        self.unlocatedFindings = unlocatedFindings
    }
}

public enum RedactionEvent: Sendable {
    case ocrCompleted(OCRResult)
    case suggestions([RedactionSuggestion], stage: RedactionStage)
    case skippedLines(indices: [Int], reason: String)
    case degraded(DegradeReason)
    case finished(RedactionSummary)
}

public protocol RedactionPipeline: Sendable {
    func run(_ request: RedactionRequest) -> AsyncThrowingStream<RedactionEvent, Error>
}

/// 占位打码管线（保留供契约测试及空实现替身使用）。
public actor PlaceholderRedactionPipeline: RedactionPipeline {
    public init() {}

    public nonisolated func run(_ request: RedactionRequest) -> AsyncThrowingStream<RedactionEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.finished(RedactionSummary(totalCount: 0, unlocatedCount: 0, durationMilliseconds: 0)))
            continuation.finish()
        }
    }
}
