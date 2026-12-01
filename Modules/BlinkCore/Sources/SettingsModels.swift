import Foundation

/// 截图导出图片格式。
public enum ExportImageFormat: String, Sendable, CaseIterable, Codable, Hashable {
    case png
    case jpeg
    case heic

    /// 导出文件扩展名。
    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .heic: "heic"
        }
    }

    /// 面向界面展示的格式名称。
    public var displayName: String {
        switch self {
        case .png: "PNG"
        case .jpeg: "JPEG"
        case .heic: "HEIC"
        }
    }
}

/// 本地 AI 语义打码引擎偏好选择。
public enum AIEnginePreference: String, Sendable, CaseIterable, Codable, Hashable {
    /// 自动按优先级选择可用后端（Apple Intelligence → 内嵌 MLX 模型 → OpenAI 兼容端点 → 仅快速通道）。
    case auto
    /// 仅使用 macOS 系统 Apple Foundation Models。
    case appleIntelligence
    /// 使用内置离线 MLX 量化模型。
    case embeddedMLX
    /// 使用用户配置的 OpenAI 兼容 HTTP 端点（如 Ollama / LM Studio / 自定义服务）。
    case openAICompatible
    /// 显式使用可选云端 Decisions API（零输出 Token 并行判别，严禁在 `.auto` 下自动触发）。
    case decisionsAPI

    /// 面向界面展示的中文引擎名称。
    public var displayName: String {
        switch self {
        case .auto: "自动优先"
        case .appleIntelligence: "Apple Intelligence"
        case .embeddedMLX: "内嵌离线模型 (MLX)"
        case .openAICompatible: "OpenAI 兼容 API"
        case .decisionsAPI: "云端决策 API"
        }
    }
}

/// 可选云端 Decisions API 服务商预设。
public enum DecisionsAPIProvider: String, Sendable, CaseIterable, Codable, Hashable {
    case openAI
    case gemini

    /// 服务商默认 API 基础地址。
    public var defaultBaseURL: String {
        switch self {
        case .openAI: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    /// 服务商默认决策模型名称。
    public var defaultModelName: String {
        switch self {
        case .openAI: "gpt-6-luna"
        case .gemini: "gemini-decision-1"
        }
    }

    /// 面向界面展示的服务商名称。
    public var displayName: String {
        switch self {
        case .openAI: "OpenAI Decisions"
        case .gemini: "Gemini Decisions"
        }
    }
}

/// 可选云端 Decisions API 连接与阈值配置（API Key 严禁存于此结构体，统一保存在系统 Keychain）。
public struct DecisionsAPIConfig: Sendable, Codable, Equatable, Hashable {
    public var provider: DecisionsAPIProvider
    public var baseURL: String
    public var modelName: String
    /// 自动勾选打码的置信度阈值（默认 0.65）。
    public var autoRedactThreshold: Float
    /// 进入软建议列表（默认不勾选，待人工确认）的最低置信度阈值（默认 0.35）。
    public var candidateSuggestionThreshold: Float
    /// 单次请求超时时间（秒，默认 15）。
    public var timeoutSeconds: Int

    public init(
        provider: DecisionsAPIProvider = .openAI,
        baseURL: String? = nil,
        modelName: String? = nil,
        autoRedactThreshold: Float = 0.65,
        candidateSuggestionThreshold: Float = 0.35,
        timeoutSeconds: Int = 15
    ) {
        self.provider = provider
        self.baseURL = baseURL ?? provider.defaultBaseURL
        self.modelName = modelName ?? provider.defaultModelName
        let clampedAuto = min(max(autoRedactThreshold, 0.05), 0.99)
        self.autoRedactThreshold = clampedAuto
        self.candidateSuggestionThreshold = min(max(candidateSuggestionThreshold, 0.0), clampedAuto)
        self.timeoutSeconds = max(5, timeoutSeconds)
    }

    public static let `default` = DecisionsAPIConfig()

    /// 端点地址与模型名称均非空且 URL 合法时视为已就绪。
    public var isConfigured: Bool {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty,
              !trimmedModel.isEmpty,
              let url = URL(string: trimmedBase),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            return false
        }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case baseURL
        case modelName
        case autoRedactThreshold
        case candidateSuggestionThreshold
        case timeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProvider = try container.decodeIfPresent(DecisionsAPIProvider.self, forKey: .provider) ?? .openAI
        provider = decodedProvider

        let rawBase = try container.decodeIfPresent(String.self, forKey: .baseURL)
        baseURL = rawBase ?? decodedProvider.defaultBaseURL

        let rawModel = try container.decodeIfPresent(String.self, forKey: .modelName)
        modelName = rawModel ?? decodedProvider.defaultModelName

        let rawAuto: Float
        if let val = try? container.decodeIfPresent(Float.self, forKey: .autoRedactThreshold) {
            rawAuto = val
        } else if let val = try? container.decodeIfPresent(Double.self, forKey: .autoRedactThreshold) {
            rawAuto = Float(val)
        } else {
            rawAuto = 0.65
        }
        let clampedAuto = min(max(rawAuto, 0.05), 0.99)
        autoRedactThreshold = clampedAuto

        let rawCandidate: Float
        if let val = try? container.decodeIfPresent(Float.self, forKey: .candidateSuggestionThreshold) {
            rawCandidate = val
        } else if let val = try? container.decodeIfPresent(Double.self, forKey: .candidateSuggestionThreshold) {
            rawCandidate = Float(val)
        } else {
            rawCandidate = 0.35
        }
        candidateSuggestionThreshold = min(max(rawCandidate, 0.0), clampedAuto)

        if let intTimeout = try? container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) {
            timeoutSeconds = max(5, intTimeout)
        } else if let doubleTimeout = try? container.decodeIfPresent(Double.self, forKey: .timeoutSeconds) {
            timeoutSeconds = max(5, Int(doubleTimeout.rounded()))
        } else {
            timeoutSeconds = 15
        }
    }
}

/// OpenAI 兼容 API 常见本地与自定义服务商预设。
public enum OpenAIPresetProvider: String, Sendable, CaseIterable, Codable, Hashable {
    case ollama
    case lmStudio
    case custom

    /// 对应服务商的默认 API 基础地址。
    public var defaultBaseURL: String {
        switch self {
        case .ollama: "http://127.0.0.1:11434/v1"
        case .lmStudio: "http://127.0.0.1:1234/v1"
        case .custom: ""
        }
    }

    /// 面向界面展示的服务商名称。
    public var displayName: String {
        switch self {
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .custom: "自定义"
        }
    }
}

/// OpenAI 兼容端点连接配置（API Key 严禁存于此结构体，统一保存在系统 Keychain）。
public struct OpenAICompatibleConfig: Sendable, Codable, Equatable, Hashable {
    public var provider: OpenAIPresetProvider
    public var baseURL: String
    public var modelName: String
    public var timeoutSeconds: Int

    public init(
        provider: OpenAIPresetProvider = .ollama,
        baseURL: String = OpenAIPresetProvider.ollama.defaultBaseURL,
        modelName: String = "",
        timeoutSeconds: Int = 30
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.modelName = modelName
        self.timeoutSeconds = max(5, timeoutSeconds)
    }

    public static let `default` = OpenAICompatibleConfig()

    /// 端点地址与模型名称均非空且 URL 合法时视为已就绪。
    public var isConfigured: Bool {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty,
              !trimmedModel.isEmpty,
              let url = URL(string: trimmedBase),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            return false
        }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case provider
        case baseURL
        case modelName
        case timeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedProvider = try container.decodeIfPresent(OpenAIPresetProvider.self, forKey: .provider) ?? .ollama
        provider = decodedProvider
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? decodedProvider.defaultBaseURL
        modelName = try container.decodeIfPresent(String.self, forKey: .modelName) ?? ""
        if let intTimeout = try? container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) {
            timeoutSeconds = max(5, intTimeout)
        } else if let doubleTimeout = try? container.decodeIfPresent(Double.self, forKey: .timeoutSeconds) {
            timeoutSeconds = max(5, Int(doubleTimeout.rounded()))
        } else {
            timeoutSeconds = 30
        }
    }
}

/// 内嵌离线 MLX 模型偏好配置。
public struct EmbeddedModelConfig: Sendable, Codable, Equatable, Hashable {
    /// 默认推荐的轻量中文 4-bit 量化模型仓库 ID。
    public static let defaultModelID = "mlx-community/Qwen3-1.7B-4bit"

    public var selectedModelID: String
    /// 可选 Hugging Face 镜像地址（如 `https://hf-mirror.com`），为空时直连官方站点。
    public var mirrorBaseURL: String?
    /// 推理空闲后自动卸载内存模型权重的时长（分钟，默认 5）。
    public var idleUnloadMinutes: Int

    public init(
        selectedModelID: String = EmbeddedModelConfig.defaultModelID,
        mirrorBaseURL: String? = nil,
        idleUnloadMinutes: Int = 5
    ) {
        self.selectedModelID = selectedModelID
        self.mirrorBaseURL = mirrorBaseURL
        self.idleUnloadMinutes = max(1, idleUnloadMinutes)
    }

    public static let `default` = EmbeddedModelConfig()

    private enum CodingKeys: String, CodingKey {
        case selectedModelID
        case mirrorBaseURL
        case idleUnloadMinutes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try container.decodeIfPresent(String.self, forKey: .selectedModelID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        selectedModelID = (decodedID?.isEmpty == false) ? decodedID! : Self.defaultModelID
        let rawMirror = try container.decodeIfPresent(String.self, forKey: .mirrorBaseURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        mirrorBaseURL = (rawMirror?.isEmpty == false) ? rawMirror : nil
        idleUnloadMinutes = max(1, try container.decodeIfPresent(Int.self, forKey: .idleUnloadMinutes) ?? 5)
    }
}

/// 快速通道（视觉、结构化规则与本地实体识别）各检测项的独立开关配置。
public struct FastRedactionPreferences: Sendable, Codable, Equatable, Hashable {
    /// 全部独立检测项总数。
    public static let totalDetectorCount: Int = 16

    // MARK: 视觉图像
    /// 人脸检测开关。
    public var face: Bool
    /// 二维码与条码检测开关。
    public var barcode: Bool

    // MARK: 个人身份与联系
    /// 手机号与固定电话规则开关。
    public var phone: Bool
    /// 邮箱规则开关。
    public var email: Bool
    /// 身份证与证件号规则开关。
    public var idNumber: Bool
    /// 人名识别开关（字段锚定 + 本地实体识别）。
    public var personName: Bool
    /// 详细住址识别开关（街道门牌住址，自动保留孤立国家/省/城市）。
    public var address: Bool
    /// 组织与公司名识别开关（自动保留知名公共品牌）。
    public var organization: Bool

    // MARK: 财务与日常
    /// 银行卡号规则开关。
    public var bankCard: Bool
    /// 薪资与账户金额字段开关。
    public var financialAmount: Bool
    /// 中国大陆车牌号规则开关。
    public var licensePlate: Bool

    // MARK: 网络与开发
    /// 公网 IP（IPv4 / IPv6）规则开关（默认开启，自动豁免回环、子网掩码与常见公共 DNS）。
    public var publicIP: Bool
    /// 内网 / 私有 IP（RFC 1918 / CGNAT / ULA / 链路本地等）规则开关（默认关闭）。
    public var privateIP: Bool
    /// 网卡 MAC 地址规则开关（默认关闭）。
    public var macAddress: Bool
    /// 网址与链接（HTTP/HTTPS）规则开关（默认关闭）。
    public var url: Bool
    /// API Key / Token 等凭证规则开关。
    public var credential: Bool

    public init(
        face: Bool = true,
        barcode: Bool = true,
        phone: Bool = true,
        email: Bool = true,
        idNumber: Bool = true,
        personName: Bool = true,
        address: Bool = true,
        organization: Bool = true,
        bankCard: Bool = true,
        financialAmount: Bool = true,
        licensePlate: Bool = true,
        publicIP: Bool = true,
        privateIP: Bool = false,
        macAddress: Bool = false,
        url: Bool = false,
        credential: Bool = true
    ) {
        self.face = face
        self.barcode = barcode
        self.phone = phone
        self.email = email
        self.idNumber = idNumber
        self.personName = personName
        self.address = address
        self.organization = organization
        self.bankCard = bankCard
        self.financialAmount = financialAmount
        self.licensePlate = licensePlate
        self.publicIP = publicIP
        self.privateIP = privateIP
        self.macAddress = macAddress
        self.url = url
        self.credential = credential
    }

    public static let `default` = FastRedactionPreferences()

    /// 当前已启用的检测项数量。
    public var enabledCount: Int {
        [
            face, barcode,
            phone, email, idNumber, personName, address, organization,
            bankCard, financialAmount, licensePlate,
            publicIP, privateIP, macAddress, url, credential,
        ].filter { $0 }.count
    }

    /// 是否至少启用了一项基于本地自然语言实体的类别（人名、详细地址或组织）。
    public var hasAnyEntityDetectionEnabled: Bool {
        personName || address || organization
    }

    private enum CodingKeys: String, CodingKey {
        case face
        case barcode
        case phone
        case email
        case idNumber
        case personName
        case address
        case organization
        case bankCard
        case financialAmount
        case licensePlate
        case publicIP
        case privateIP
        case macAddress
        case url
        case credential
        // 兼容旧版配置键（仅用于反序列化迁移）
        case ipAddress
        case naturalLanguageNER
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        face = try container.decodeIfPresent(Bool.self, forKey: .face) ?? true
        barcode = try container.decodeIfPresent(Bool.self, forKey: .barcode) ?? true
        phone = try container.decodeIfPresent(Bool.self, forKey: .phone) ?? true
        email = try container.decodeIfPresent(Bool.self, forKey: .email) ?? true
        idNumber = try container.decodeIfPresent(Bool.self, forKey: .idNumber) ?? true

        let legacyNER = try container.decodeIfPresent(Bool.self, forKey: .naturalLanguageNER)
        personName = try container.decodeIfPresent(Bool.self, forKey: .personName) ?? legacyNER ?? true
        address = try container.decodeIfPresent(Bool.self, forKey: .address) ?? legacyNER ?? true
        organization = try container.decodeIfPresent(Bool.self, forKey: .organization) ?? legacyNER ?? true

        bankCard = try container.decodeIfPresent(Bool.self, forKey: .bankCard) ?? true
        financialAmount = try container.decodeIfPresent(Bool.self, forKey: .financialAmount) ?? true
        licensePlate = try container.decodeIfPresent(Bool.self, forKey: .licensePlate) ?? true

        let legacyIP = try container.decodeIfPresent(Bool.self, forKey: .ipAddress)
        publicIP = try container.decodeIfPresent(Bool.self, forKey: .publicIP) ?? legacyIP ?? true
        privateIP = try container.decodeIfPresent(Bool.self, forKey: .privateIP) ?? false
        macAddress = try container.decodeIfPresent(Bool.self, forKey: .macAddress) ?? false
        url = try container.decodeIfPresent(Bool.self, forKey: .url) ?? false
        credential = try container.decodeIfPresent(Bool.self, forKey: .credential) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(face, forKey: .face)
        try container.encode(barcode, forKey: .barcode)
        try container.encode(phone, forKey: .phone)
        try container.encode(email, forKey: .email)
        try container.encode(idNumber, forKey: .idNumber)
        try container.encode(personName, forKey: .personName)
        try container.encode(address, forKey: .address)
        try container.encode(organization, forKey: .organization)
        try container.encode(bankCard, forKey: .bankCard)
        try container.encode(financialAmount, forKey: .financialAmount)
        try container.encode(licensePlate, forKey: .licensePlate)
        try container.encode(publicIP, forKey: .publicIP)
        try container.encode(privateIP, forKey: .privateIP)
        try container.encode(macAddress, forKey: .macAddress)
        try container.encode(url, forKey: .url)
        try container.encode(credential, forKey: .credential)
    }
}

/// 用户自定义文本打码规则类型。
public enum CustomRuleKind: String, Sendable, Codable, CaseIterable, Hashable {
    case keyword
    case regex
}

/// 用户自定义文本打码规则（关键词或正则表达式）。
public struct CustomTextRule: Sendable, Identifiable, Hashable, Codable {
    public let id: UUID
    public var pattern: String
    public var kind: CustomRuleKind
    public var category: SensitiveCategory
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        pattern: String,
        kind: CustomRuleKind = .keyword,
        category: SensitiveCategory = .custom,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.pattern = pattern
        self.kind = kind
        self.category = category
        self.isEnabled = isEnabled
    }
}

/// 应用全局偏好设置模型。
public struct AppSettings: Sendable, Codable, Equatable {
    public var captureHotKey: HotKeyDescriptor?
    public var captureOCRHotKey: HotKeyDescriptor?
    public var pinHotKey: HotKeyDescriptor?
    public var capturePinHotKey: HotKeyDescriptor?
    public var captureAIRedactHotKey: HotKeyDescriptor?
    public var captureQuickSaveHotKey: HotKeyDescriptor?
    public var captureAssistantHotKey: HotKeyDescriptor?
    public var captureFullscreenHotKey: HotKeyDescriptor?
    public var showsCursorInCapture: Bool
    public var defaultExportFormat: ExportImageFormat
    public var defaultSaveDirectoryPath: String
    public var defaultRedactionStyle: RedactionStyle
    public var launchAtLogin: Bool
    public var aiRedactionEnabled: Bool
    public var selectedPresetID: UUID?
    public var fastRedaction: FastRedactionPreferences
    public var customRules: [CustomTextRule]
    public var aiEnginePreference: AIEnginePreference
    public var openAICompatible: OpenAICompatibleConfig
    public var embeddedModel: EmbeddedModelConfig
    /// 可选云端 Decisions API 连接与置信度阈值配置。
    public var decisionsAPI: DecisionsAPIConfig
    /// 框选区域完成后是否自动执行静默快速通道打码。
    public var autoFastRedactOnSelection: Bool
    /// 是否让所有敏感类型统一使用默认打码风格；关闭后按类别自动区分。
    public var unifyRedactionStyle: Bool

    public init(
        captureHotKey: HotKeyDescriptor? = .defaultCapture,
        pinHotKey: HotKeyDescriptor? = .defaultPin,
        showsCursorInCapture: Bool = false,
        defaultExportFormat: ExportImageFormat = .png,
        defaultSaveDirectoryPath: String = AppSettings.resolvedDefaultSaveDirectoryPath(),
        defaultRedactionStyle: RedactionStyle = .pixelate,
        launchAtLogin: Bool = false,
        aiRedactionEnabled: Bool = true,
        selectedPresetID: UUID? = nil,
        fastRedaction: FastRedactionPreferences = .default,
        customRules: [CustomTextRule] = [],
        aiEnginePreference: AIEnginePreference = .auto,
        openAICompatible: OpenAICompatibleConfig = .default,
        embeddedModel: EmbeddedModelConfig = .default,
        autoFastRedactOnSelection: Bool = true,
        unifyRedactionStyle: Bool = true,
        decisionsAPI: DecisionsAPIConfig = .default,
        captureOCRHotKey: HotKeyDescriptor? = .defaultCaptureOCR,
        capturePinHotKey: HotKeyDescriptor? = nil,
        captureAIRedactHotKey: HotKeyDescriptor? = nil,
        captureQuickSaveHotKey: HotKeyDescriptor? = nil,
        captureAssistantHotKey: HotKeyDescriptor? = nil,
        captureFullscreenHotKey: HotKeyDescriptor? = nil
    ) {
        self.captureHotKey = captureHotKey
        self.captureOCRHotKey = captureOCRHotKey
        self.pinHotKey = pinHotKey
        self.capturePinHotKey = capturePinHotKey
        self.captureAIRedactHotKey = captureAIRedactHotKey
        self.captureQuickSaveHotKey = captureQuickSaveHotKey
        self.captureAssistantHotKey = captureAssistantHotKey
        self.captureFullscreenHotKey = captureFullscreenHotKey
        self.showsCursorInCapture = showsCursorInCapture
        self.defaultExportFormat = defaultExportFormat
        self.defaultSaveDirectoryPath = defaultSaveDirectoryPath
        self.defaultRedactionStyle = defaultRedactionStyle
        self.launchAtLogin = launchAtLogin
        self.aiRedactionEnabled = aiRedactionEnabled
        self.selectedPresetID = selectedPresetID
        self.fastRedaction = fastRedaction
        self.customRules = customRules
        self.aiEnginePreference = aiEnginePreference
        self.openAICompatible = openAICompatible
        self.embeddedModel = embeddedModel
        self.decisionsAPI = decisionsAPI
        self.autoFastRedactOnSelection = autoFastRedactOnSelection
        self.unifyRedactionStyle = unifyRedactionStyle
    }

    public static let `default` = AppSettings()

    /// 按全局动作读取已配置的快捷键（`nil` 表示已停用或未绑定）。
    public func hotKey(for action: HotKeyAction) -> HotKeyDescriptor? {
        switch action {
        case .capture: captureHotKey
        case .captureOCR: captureOCRHotKey
        case .pinClipboard: pinHotKey
        case .capturePin: capturePinHotKey
        case .captureAIRedact: captureAIRedactHotKey
        case .captureQuickSave: captureQuickSaveHotKey
        case .captureAssistant: captureAssistantHotKey
        case .captureFullscreen: captureFullscreenHotKey
        }
    }

    /// 按全局动作写入或清空（传 `nil` 停用）快捷键配置。
    public mutating func setHotKey(_ descriptor: HotKeyDescriptor?, for action: HotKeyAction) {
        switch action {
        case .capture: captureHotKey = descriptor
        case .captureOCR: captureOCRHotKey = descriptor
        case .pinClipboard: pinHotKey = descriptor
        case .capturePin: capturePinHotKey = descriptor
        case .captureAIRedact: captureAIRedactHotKey = descriptor
        case .captureQuickSave: captureQuickSaveHotKey = descriptor
        case .captureAssistant: captureAssistantHotKey = descriptor
        case .captureFullscreen: captureFullscreenHotKey = descriptor
        }
    }

    /// 默认保存目录 URL。
    public var defaultSaveDirectoryURL: URL {
        URL(fileURLWithPath: defaultSaveDirectoryPath, isDirectory: true)
    }

    /// 解析默认保存目录路径：优先桌面目录，不可用时回退下载目录或用户主目录。
    public static func resolvedDefaultSaveDirectoryPath() -> String {
        let fileManager = FileManager.default
        if let desktop = fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first {
            return desktop.path(percentEncoded: false)
        }
        if let downloads = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            return downloads.path(percentEncoded: false)
        }
        return fileManager.homeDirectoryForCurrentUser.path(percentEncoded: false)
    }

    private enum CodingKeys: String, CodingKey {
        case captureHotKey
        case captureOCRHotKey
        case pinHotKey
        case capturePinHotKey
        case captureAIRedactHotKey
        case captureQuickSaveHotKey
        case captureAssistantHotKey
        case captureFullscreenHotKey
        case showsCursorInCapture
        case defaultExportFormat
        case defaultSaveDirectoryPath
        case defaultRedactionStyle
        case launchAtLogin
        case aiRedactionEnabled
        case selectedPresetID
        case fastRedaction
        case customRules
        case aiEnginePreference
        case openAICompatible
        case embeddedModel
        case decisionsAPI
        case autoFastRedactOnSelection
        case unifyRedactionStyle
    }

    private static func decodeHotKey(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        defaultValue: HotKeyDescriptor?
    ) throws -> HotKeyDescriptor? {
        if container.contains(key) {
            return try container.decodeIfPresent(HotKeyDescriptor.self, forKey: key)
        }
        return defaultValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        captureHotKey = try Self.decodeHotKey(from: container, forKey: .captureHotKey, defaultValue: .defaultCapture)
        captureOCRHotKey = try Self.decodeHotKey(from: container, forKey: .captureOCRHotKey, defaultValue: .defaultCaptureOCR)
        pinHotKey = try Self.decodeHotKey(from: container, forKey: .pinHotKey, defaultValue: .defaultPin)
        capturePinHotKey = try Self.decodeHotKey(from: container, forKey: .capturePinHotKey, defaultValue: nil)
        captureAIRedactHotKey = try Self.decodeHotKey(from: container, forKey: .captureAIRedactHotKey, defaultValue: nil)
        captureQuickSaveHotKey = try Self.decodeHotKey(from: container, forKey: .captureQuickSaveHotKey, defaultValue: nil)
        captureAssistantHotKey = try Self.decodeHotKey(from: container, forKey: .captureAssistantHotKey, defaultValue: nil)
        captureFullscreenHotKey = try Self.decodeHotKey(from: container, forKey: .captureFullscreenHotKey, defaultValue: nil)
        showsCursorInCapture = try container.decodeIfPresent(Bool.self, forKey: .showsCursorInCapture) ?? false
        defaultExportFormat = try container.decodeIfPresent(ExportImageFormat.self, forKey: .defaultExportFormat) ?? .png
        defaultSaveDirectoryPath = try container.decodeIfPresent(String.self, forKey: .defaultSaveDirectoryPath)
            ?? Self.resolvedDefaultSaveDirectoryPath()
        defaultRedactionStyle = try container.decodeIfPresent(RedactionStyle.self, forKey: .defaultRedactionStyle) ?? .pixelate
        launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        aiRedactionEnabled = try container.decodeIfPresent(Bool.self, forKey: .aiRedactionEnabled) ?? true
        selectedPresetID = try container.decodeIfPresent(UUID.self, forKey: .selectedPresetID)
        fastRedaction = try container.decodeIfPresent(FastRedactionPreferences.self, forKey: .fastRedaction) ?? .default
        customRules = try container.decodeIfPresent([CustomTextRule].self, forKey: .customRules) ?? []
        aiEnginePreference = try container.decodeIfPresent(AIEnginePreference.self, forKey: .aiEnginePreference) ?? .auto
        openAICompatible = try container.decodeIfPresent(OpenAICompatibleConfig.self, forKey: .openAICompatible) ?? .default
        embeddedModel = try container.decodeIfPresent(EmbeddedModelConfig.self, forKey: .embeddedModel) ?? .default
        decisionsAPI = try container.decodeIfPresent(DecisionsAPIConfig.self, forKey: .decisionsAPI) ?? .default
        autoFastRedactOnSelection = try container.decodeIfPresent(Bool.self, forKey: .autoFastRedactOnSelection) ?? true
        unifyRedactionStyle = try container.decodeIfPresent(Bool.self, forKey: .unifyRedactionStyle) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // 显式写入全部快捷键字段（含 null），区分「用户主动停用」与「旧版 JSON 缺少字段」。
        try container.encode(captureHotKey, forKey: .captureHotKey)
        try container.encode(captureOCRHotKey, forKey: .captureOCRHotKey)
        try container.encode(pinHotKey, forKey: .pinHotKey)
        try container.encode(capturePinHotKey, forKey: .capturePinHotKey)
        try container.encode(captureAIRedactHotKey, forKey: .captureAIRedactHotKey)
        try container.encode(captureQuickSaveHotKey, forKey: .captureQuickSaveHotKey)
        try container.encode(captureAssistantHotKey, forKey: .captureAssistantHotKey)
        try container.encode(captureFullscreenHotKey, forKey: .captureFullscreenHotKey)
        try container.encode(showsCursorInCapture, forKey: .showsCursorInCapture)
        try container.encode(defaultExportFormat, forKey: .defaultExportFormat)
        try container.encode(defaultSaveDirectoryPath, forKey: .defaultSaveDirectoryPath)
        try container.encode(defaultRedactionStyle, forKey: .defaultRedactionStyle)
        try container.encode(launchAtLogin, forKey: .launchAtLogin)
        try container.encode(aiRedactionEnabled, forKey: .aiRedactionEnabled)
        try container.encodeIfPresent(selectedPresetID, forKey: .selectedPresetID)
        try container.encode(fastRedaction, forKey: .fastRedaction)
        try container.encode(customRules, forKey: .customRules)
        try container.encode(aiEnginePreference, forKey: .aiEnginePreference)
        try container.encode(openAICompatible, forKey: .openAICompatible)
        try container.encode(embeddedModel, forKey: .embeddedModel)
        try container.encode(decisionsAPI, forKey: .decisionsAPI)
        try container.encode(autoFastRedactOnSelection, forKey: .autoFastRedactOnSelection)
        try container.encode(unifyRedactionStyle, forKey: .unifyRedactionStyle)
    }
}
