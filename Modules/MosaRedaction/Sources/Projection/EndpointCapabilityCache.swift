import Foundation

/// OpenAI 兼容端点的 `response_format` 协商档位。
public enum EndpointResponseFormatTier: Int, Sendable, Hashable, Comparable {
    case jsonSchemaStrict = 2
    case jsonObject = 1
    case none = 0

    public static func < (lhs: EndpointResponseFormatTier, rhs: EndpointResponseFormatTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// 端点拒绝当前档位时逐级降档。
    public var nextFallback: EndpointResponseFormatTier? {
        switch self {
        case .jsonSchemaStrict: .jsonObject
        case .jsonObject: EndpointResponseFormatTier.none
        case .none: nil
        }
    }
}

/// 针对推理/思考模型的思考控制策略。
public enum EndpointThinkingMode: String, Sendable, Hashable {
    /// 正常请求，不附加思考关闭参数。
    case standard
    /// 附加 `reasoning_effort: "minimal"`（OpenAI o/gpt-5 及兼容网关）。
    case reasoningEffortMinimal
    /// 附加 `chat_template_kwargs: {"enable_thinking": false}`（vLLM / Qwen3 网关）。
    case chatTemplateDisableThinking
    /// 在用户消息尾部附加 `/no_think`（兼容 Qwen3 / Ollama）。
    case noThinkSuffix
}

/// 端点能力协商缓存：按 `(normalizedBaseURL, modelName)` 记录已验证有效的 `response_format` 档位与思考控制方式，
/// 避免每次请求重复踩 400/422 降级或思考占满 `max_tokens`。
public actor EndpointCapabilityCache {
    public static let shared = EndpointCapabilityCache()

    public struct Key: Hashable, Sendable {
        public let endpoint: String
        public let model: String

        public init(baseURL: URL, modelName: String) {
            endpoint = baseURL.absoluteString.lowercased()
            model = modelName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    private var formatTierByKey: [Key: EndpointResponseFormatTier] = [:]
    private var thinkingModeByKey: [Key: EndpointThinkingMode] = [:]

    public init() {}

    public func responseFormatTier(for key: Key) -> EndpointResponseFormatTier {
        formatTierByKey[key] ?? .jsonSchemaStrict
    }

    public func setResponseFormatTier(_ tier: EndpointResponseFormatTier, for key: Key) {
        formatTierByKey[key] = tier
    }

    public func thinkingMode(for key: Key) -> EndpointThinkingMode {
        thinkingModeByKey[key] ?? .standard
    }

    public func setThinkingMode(_ mode: EndpointThinkingMode, for key: Key) {
        thinkingModeByKey[key] = mode
    }

    public func reset() {
        formatTierByKey.removeAll()
        thinkingModeByKey.removeAll()
    }
}
