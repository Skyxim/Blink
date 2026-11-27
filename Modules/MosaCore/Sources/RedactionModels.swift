import Foundation

/// 敏感信息类别（供规则引擎与本地语义大模型共用）。
public enum SensitiveCategory: String, Sendable, CaseIterable, Codable, Hashable {
    case face
    case barcode
    case personName
    case address
    case phone
    case email
    case idNumber
    case financial
    case credential
    case internalHost
    case organization
    case custom
}

/// 打码遮罩样式。
public enum RedactionStyle: String, Sendable, Codable, Hashable {
    case solidBlock
    case pixelate
    case gaussianBlur
}

/// 打码建议来源。
public enum DetectionSource: Sendable, Hashable, Codable {
    case face
    case barcode
    case rule(ruleID: String)
    case keyword
    case semantic(engineID: String)
}

/// 由来源锚点稳定派生的打码建议唯一标识。
public struct SuggestionID: Sendable, Hashable, Codable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

/// 单条可编辑打码建议。
public struct RedactionSuggestion: Sendable, Identifiable, Hashable {
    public let id: SuggestionID
    public var regions: [PixelRect]
    public let category: SensitiveCategory
    public let source: DetectionSource
    public let style: RedactionStyle
    public let reason: String?
    public var isEnabled: Bool

    public init(
        id: SuggestionID,
        regions: [PixelRect],
        category: SensitiveCategory,
        source: DetectionSource,
        style: RedactionStyle,
        reason: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.regions = regions
        self.category = category
        self.source = source
        self.style = style
        self.reason = reason
        self.isEnabled = isEnabled
    }
}

/// 用户可配置的自定义打码 Prompt 预设模板。
public struct PromptPreset: Sendable, Identifiable, Hashable, Codable {
    public let id: UUID
    public var name: String
    public var body: String
    public var categories: [SensitiveCategory]
    public let isBuiltIn: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        body: String,
        categories: [SensitiveCategory],
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.body = body
        self.categories = categories
        self.isBuiltIn = isBuiltIn
    }
}
