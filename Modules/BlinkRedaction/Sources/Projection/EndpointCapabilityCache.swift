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
    /// 附加 `reasoning_effort: "low"`（OpenAI o/gpt-5 及兼容网关；该字段目前不接受 `minimal`）。
    case reasoningEffortLow
    /// 附加 `reasoning: {"effort": "low"}`（OpenRouter 等网关）。
    case openRouterReasoningLow
    /// 附加 `thinking: {"type": "disabled"}`（Anthropic 兼容网关）。
    case disabledThinking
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
        thinkingRejectedModesByKey.removeAll()
    }

    private var thinkingRejectedModesByKey: [Key: Set<EndpointThinkingMode>] = [:]

    /// 返回下一个尚未被端点明确拒绝的思考控制模式；`standard` 永不出现在自动尝试序列中。
    public func nextThinkingMode(after rejected: EndpointThinkingMode?, for key: Key) -> EndpointThinkingMode? {
        var rejectedSet = thinkingRejectedModesByKey[key] ?? []
        if let rejected {
            rejectedSet.insert(rejected)
            thinkingRejectedModesByKey[key] = rejectedSet
        }
        return Self.negotiationOrder.first { !rejectedSet.contains($0) }
    }

    /// 端点成功后清空对应拒绝记录，避免旧错误永久污染后续请求。
    public func markThinkingModeSucceeded(_ mode: EndpointThinkingMode, for key: Key) {
        thinkingRejectedModesByKey[key] = nil
        thinkingModeByKey[key] = mode
    }

    /// 标记某模式已因输出预算耗尽而失败，后续协商直接跳过。
    public func rejectThinkingMode(_ mode: EndpointThinkingMode, for key: Key) {
        thinkingRejectedModesByKey[key, default: []].insert(mode)
    }

    /// 思考控制参数依次降级的固定顺序。
    public static let negotiationOrder: [EndpointThinkingMode] = [
        .reasoningEffortLow,
        .noThinkSuffix,
        .openRouterReasoningLow,
        .chatTemplateDisableThinking,
        .disabledThinking,
    ]
}
