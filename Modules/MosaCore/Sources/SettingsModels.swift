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

/// 快速通道（视觉检测与结构化规则）各检测项的独立开关配置。
public struct FastRedactionPreferences: Sendable, Codable, Equatable, Hashable {
    /// 人脸检测开关。
    public var face: Bool
    /// 二维码与条码检测开关。
    public var barcode: Bool
    /// 手机号规则开关。
    public var phone: Bool
    /// 邮箱规则开关。
    public var email: Bool
    /// 身份证号规则开关。
    public var idNumber: Bool
    /// 银行卡号规则开关。
    public var bankCard: Bool
    /// IP 地址（IPv4 / IPv6）规则开关。
    public var ipAddress: Bool
    /// API Key / Token 等凭证规则开关。
    public var credential: Bool
    /// macOS 内置 NaturalLanguage 命名实体识别（人名、组织、地名）开关。
    public var naturalLanguageNER: Bool

    public init(
        face: Bool = true,
        barcode: Bool = true,
        phone: Bool = true,
        email: Bool = true,
        idNumber: Bool = true,
        bankCard: Bool = true,
        ipAddress: Bool = true,
        credential: Bool = true,
        naturalLanguageNER: Bool = true
    ) {
        self.face = face
        self.barcode = barcode
        self.phone = phone
        self.email = email
        self.idNumber = idNumber
        self.bankCard = bankCard
        self.ipAddress = ipAddress
        self.credential = credential
        self.naturalLanguageNER = naturalLanguageNER
    }

    public static let `default` = FastRedactionPreferences()

    private enum CodingKeys: String, CodingKey {
        case face
        case barcode
        case phone
        case email
        case idNumber
        case bankCard
        case ipAddress
        case credential
        case naturalLanguageNER
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        face = try container.decodeIfPresent(Bool.self, forKey: .face) ?? true
        barcode = try container.decodeIfPresent(Bool.self, forKey: .barcode) ?? true
        phone = try container.decodeIfPresent(Bool.self, forKey: .phone) ?? true
        email = try container.decodeIfPresent(Bool.self, forKey: .email) ?? true
        idNumber = try container.decodeIfPresent(Bool.self, forKey: .idNumber) ?? true
        bankCard = try container.decodeIfPresent(Bool.self, forKey: .bankCard) ?? true
        ipAddress = try container.decodeIfPresent(Bool.self, forKey: .ipAddress) ?? true
        credential = try container.decodeIfPresent(Bool.self, forKey: .credential) ?? true
        naturalLanguageNER = try container.decodeIfPresent(Bool.self, forKey: .naturalLanguageNER) ?? true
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
    public var captureHotKey: HotKeyDescriptor
    public var pinHotKey: HotKeyDescriptor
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
        captureHotKey: HotKeyDescriptor = .defaultCapture,
        pinHotKey: HotKeyDescriptor = .defaultPin,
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
        decisionsAPI: DecisionsAPIConfig = .default
    ) {
        self.captureHotKey = captureHotKey
        self.pinHotKey = pinHotKey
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
        case pinHotKey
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        captureHotKey = try container.decodeIfPresent(HotKeyDescriptor.self, forKey: .captureHotKey) ?? .defaultCapture
        pinHotKey = try container.decodeIfPresent(HotKeyDescriptor.self, forKey: .pinHotKey) ?? .defaultPin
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
}
