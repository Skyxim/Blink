import Foundation
import BlinkCore
import OSLog

/// Gemini `gemini-decision-1` 可选云端策略适配器（纯 `URLSession`，多模态零输出 Token 并行判别）。
/// 使用 `x-goog-api-key` 请求头鉴权（严禁拼接在 URL 查询参数中或输出至日志），
/// 并强制消费经 `LocalPreRedactionGate` 脱敏后的 SoM 缩略图与 `⟦Rn⟧` 脱敏文本。
public final class GeminiDecisionsEngine: SemanticDecisionEngine, Sendable {
    public let id: EngineID = .geminiDecisions
    public let requiresSoMImage: Bool = true

    /// Gemini `gemini-decision-1` 单次请求允许的最大问题数量上限。
    public static let maxQuestionsPerRequest = 1000

    private let configProvider: @Sendable () async -> DecisionsAPIConfig
    private let secretStore: any SecretStoring
    private let secretAccount: String
    private let session: URLSession

    public init(
        configProvider: @escaping @Sendable () async -> DecisionsAPIConfig = { DecisionsAPIConfig(provider: .gemini) },
        secretStore: any SecretStoring = KeychainSecretStore(),
        secretAccount: String = KeychainSecretStore.decisionsAPIKeyAccount,
        session: URLSession = .shared
    ) {
        self.configProvider = configProvider
        self.secretStore = secretStore
        self.secretAccount = secretAccount
        self.session = session
    }

    public func detailedAvailability() async -> DetailedEngineAvailability {
        let config = await configProvider()
        return evaluateAvailability(for: config)
    }

    public func detailedAvailability(using overrideConfig: DecisionsAPIConfig?) async -> DetailedEngineAvailability {
        let config: DecisionsAPIConfig
        if let overrideConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        return evaluateAvailability(for: config)
    }

    public func prewarm() async {
        // 无状态 HTTP 端点无需本地内存预热。
    }

    public func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeDecisions(input: input, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - 连通性测试（供设置页一键校验）

    public static func testConnection(
        config: DecisionsAPIConfig,
        apiKey: String?,
        session: URLSession = .shared
    ) async throws -> String {
        let baseURL = try OpenAIDecisionsEngine.validatedBaseURL(from: config.baseURL)
        let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else {
            throw DecisionsAPIError.invalidConfiguration("尚未填写 Gemini 决策模型名称")
        }

        let timeout = TimeInterval(max(5, min(config.timeoutSeconds, 20)))
        let modelInfoURL = OpenAICompatibleEngine.endpointURL(base: baseURL, pathComponent: "models/\(modelName)")
        var request = URLRequest(url: modelInfoURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyGeminiAuthHeader(to: &request, apiKey: apiKey)

        let data: Data
        let http: HTTPURLResponse
        do {
            let (raw, response) = try await session.data(for: request)
            guard let responseHTTP = response as? HTTPURLResponse else {
                throw DecisionsAPIError.invalidResponse("non-http response")
            }
            data = raw
            http = responseHTTP
        } catch let error as DecisionsAPIError {
            throw error
        } catch {
            throw DecisionsAPIError.networkError(error.localizedDescription)
        }

        if (200 ... 299).contains(http.statusCode) {
            return "Gemini Decisions 连接正常（模型：\(modelName)）"
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw DecisionsAPIError.unauthorized
        }

        // 若代理未暴露模型元数据 GET 接口，降级执行最小 `:decide` 探测。
        if [404, 405, 501].contains(http.statusCode) {
            let probeURL = endpointURL(base: baseURL, modelName: modelName)
            var probeReq = URLRequest(url: probeURL)
            probeReq.httpMethod = "POST"
            probeReq.timeoutInterval = timeout
            probeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            probeReq.setValue("application/json", forHTTPHeaderField: "Accept")
            applyGeminiAuthHeader(to: &probeReq, apiKey: apiKey)

            let payload = GeminiDecisionsRequestPayload(
                contents: [
                    GeminiContent(parts: [.text("connectivity check")]),
                ],
                questions: [
                    DecisionsQuestionItem(id: "N0", type: "predicate", question: "Is this a test?"),
                ]
            )
            probeReq.httpBody = try JSONEncoder().encode(payload)
            let (probeData, probeResp) = try await session.data(for: probeReq)
            guard let probeHTTP = probeResp as? HTTPURLResponse else {
                throw DecisionsAPIError.invalidResponse("non-http response")
            }
            guard (200 ... 299).contains(probeHTTP.statusCode) else {
                throw OpenAIDecisionsEngine.mapHTTPError(statusCode: probeHTTP.statusCode, data: probeData)
            }
            return "Gemini Decisions 探测成功（模型：\(modelName)）"
        }

        throw OpenAIDecisionsEngine.mapHTTPError(statusCode: http.statusCode, data: data)
    }

    /// 构造批量问题数组（最高 1000 题）。
    public static func buildQuestions(
        from sceneGraph: ScreenSceneGraph,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [DecisionsQuestionItem] {
        OpenAIDecisionsEngine.buildQuestions(from: sceneGraph, maxQuestions: maxQuestions)
    }

    /// 解析 Gemini Decisions 响应 JSON 为带校准置信度的 `[NodeDecision]`。
    public static func parseDecisionsResponse(
        data: Data,
        sceneGraph: ScreenSceneGraph,
        allowsExplicitKeepOverride: Bool
    ) throws -> [NodeDecision] {
        try OpenAIDecisionsEngine.parseDecisionsResponse(
            data: data,
            sceneGraph: sceneGraph,
            allowsExplicitKeepOverride: allowsExplicitKeepOverride
        )
    }

    // MARK: - 执行编排

    private func executeDecisions(
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        let projection = input.aiProjection
        let questions: [DecisionsQuestionItem]
        if let projection, !projection.slotsByID.isEmpty {
            questions = OpenAIDecisionsEngine.buildQuestions(from: projection, maxQuestions: Self.maxQuestionsPerRequest)
        } else {
            questions = Self.buildQuestions(from: input.sceneGraph, maxQuestions: Self.maxQuestionsPerRequest)
        }
        guard !questions.isEmpty else { return }

        let config: DecisionsAPIConfig
        if let override = input.decisionsAPIConfig {
            config = override
        } else {
            config = await configProvider()
        }

        if case let .unavailable(reason) = evaluateAvailability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }

        let baseURL: URL
        do {
            baseURL = try OpenAIDecisionsEngine.validatedBaseURL(from: config.baseURL)
        } catch {
            continuation.yield(.degraded(.aiUnavailable(message: error.localizedDescription)))
            return
        }

        let apiKey = loadAPIKeySafely()
        let promptText: String
        if let projection, !projection.slotsByID.isEmpty {
            promptText = AIProjection.formatUserPrompt(
                prompt: input.prompt,
                chunkText: projection.renderedText,
                allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
            )
        } else {
            let sceneText = StructuredPromptSerializer.serialize(sceneGraph: input.sceneGraph)
            promptText = StructuredPromptSerializer.formatDecisionPrompt(
                prompt: input.prompt,
                sceneText: sceneText,
                allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
            )
        }

        var parts: [GeminiPart] = []
        if let somImage = input.somImageProvider?() {
            parts.append(.inlineData(mimeType: "image/jpeg", base64Data: somImage.jpegData.base64EncodedString()))
        }
        parts.append(.text(promptText))

        let payload = GeminiDecisionsRequestPayload(
            contents: [GeminiContent(parts: parts)],
            questions: questions
        )

        let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = Self.endpointURL(base: baseURL, modelName: modelName)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = TimeInterval(max(5, config.timeoutSeconds))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyGeminiAuthHeader(to: &request, apiKey: apiKey)

        do {
            request.httpBody = try JSONEncoder().encode(payload)
            let (data, response) = try await session.data(for: request)
            if Task.isCancelled { return }
            guard let http = response as? HTTPURLResponse else {
                continuation.yield(.degraded(.semanticError(message: "Gemini 决策端点返回非 HTTP 响应")))
                return
            }
            guard (200 ... 299).contains(http.statusCode) else {
                let err = OpenAIDecisionsEngine.mapHTTPError(statusCode: http.statusCode, data: data)
                if err == .rateLimited {
                    continuation.yield(.degraded(.rateLimitedOrBusy))
                } else {
                    continuation.yield(.degraded(.semanticError(message: err.localizedDescription)))
                }
                return
            }

            if let projection, !projection.slotsByID.isEmpty {
                let env = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(data: data, projection: projection)
                if !env.isEmpty {
                    continuation.yield(.envelope(env))
                }
            } else {
                let parsed = try Self.parseDecisionsResponse(
                    data: data,
                    sceneGraph: input.sceneGraph,
                    allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
                )
                if !parsed.isEmpty {
                    continuation.yield(.decisions(parsed))
                }
            }
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch let urlError as URLError where urlError.code == .timedOut {
            BlinkLog.redaction.warning("gemini decisions api timed out")
            continuation.yield(.degraded(.timeout))
        } catch {
            BlinkLog.redaction.error("gemini decisions api failed: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: error.localizedDescription)))
        }
    }

    // MARK: - 内部辅助

    private func evaluateAvailability(for config: DecisionsAPIConfig) -> DetailedEngineAvailability {
        guard config.isConfigured else {
            return .unavailable(.aiUnavailable(message: "尚未配置云端决策 API 地址或模型名称，请在设置中填写"))
        }
        if !OpenAIDecisionsEngine.isLocalhostURL(config.baseURL) {
            let key = loadAPIKeySafely()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if key.isEmpty {
                return .unavailable(.aiUnavailable(message: "尚未配置云端决策 API Key，请在设置中填写"))
            }
        }
        return .available
    }

    private func loadAPIKeySafely() -> String? {
        do {
            return try secretStore.loadAPIKey(account: secretAccount)
        } catch {
            BlinkLog.redaction.error("failed to load decisions api key from keychain: \(error.localizedDescription)")
            return nil
        }
    }

    static func endpointURL(base: URL, modelName: String) -> URL {
        var raw = base.absoluteString
        while raw.hasSuffix("/") { raw.removeLast() }
        if raw.hasSuffix(":decide") || raw.hasSuffix("/decisions") {
            return URL(string: raw) ?? base
        }
        let cleanModel = modelName.hasPrefix("models/") ? String(modelName.dropFirst("models/".count)) : modelName
        return URL(string: "\(raw)/models/\(cleanModel):decide") ?? base
    }

    private static func applyGeminiAuthHeader(to request: inout URLRequest, apiKey: String?) {
        guard let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return
        }
        request.setValue(trimmed, forHTTPHeaderField: "x-goog-api-key")
    }
}

// MARK: - Gemini Decisions 内部请求 DTO

private struct GeminiDecisionsRequestPayload: Encodable {
    let contents: [GeminiContent]
    let questions: [DecisionsQuestionItem]
}

private struct GeminiContent: Encodable {
    let parts: [GeminiPart]
}

private enum GeminiPart: Encodable {
    case text(String)
    case inlineData(mimeType: String, base64Data: String)

    private enum CodingKeys: String, CodingKey {
        case text
        case inlineData = "inline_data"
    }

    private struct InlineDataBody: Encodable {
        let mimeType: String
        let data: String

        private enum CodingKeys: String, CodingKey {
            case mimeType = "mime_type"
            case data
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(text):
            try container.encode(text, forKey: .text)
        case let .inlineData(mimeType, base64Data):
            try container.encode(InlineDataBody(mimeType: mimeType, data: base64Data), forKey: .inlineData)
        }
    }
}
