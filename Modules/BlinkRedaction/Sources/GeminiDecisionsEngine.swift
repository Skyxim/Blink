import Foundation
import BlinkCore
import OSLog

/// Gemini Decisions API（`POST /v1beta/decisions`，模型 `gemini-decision-1`）云端决策适配器。
/// 使用 `x-goog-api-key` 请求头鉴权（严禁拼接在 URL 查询参数中或输出至日志），
/// 消费经 `LocalPreRedactionGate` 脱敏后的 SoM 缩略图与脱敏文本，并在单次前向推理中并行判别全部槽位。
public final class GeminiDecisionsEngine: SemanticDecisionEngine, Sendable {
    public let id: EngineID = .geminiDecisions
    public let requiresSoMImage: Bool = true

    /// Gemini Decisions API 单次请求允许的最大问题数量上限。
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

    // MARK: - 连通性测试（直接探测真实 POST /v1beta/decisions 接口，不含截图像素）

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
        let probeURL = endpointURL(base: baseURL)
        var probeReq = URLRequest(url: probeURL)
        probeReq.httpMethod = "POST"
        probeReq.timeoutInterval = timeout
        probeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        probeReq.setValue("application/json", forHTTPHeaderField: "Accept")
        applyGeminiAuthHeader(to: &probeReq, apiKey: apiKey)

        let payload = GeminiDecisionsRequestPayload(
            model: modelName,
            input: .string("Connectivity check from Blink."),
            questions: [
                "probe": GeminiDecisionQuestionPayload(
                    type: "noul",
                    instructions: "Is this a connectivity check message?",
                    criteria: [
                        "true": "The input is a connectivity check.",
                        "false": "The input is not a connectivity check.",
                    ]
                ),
            ]
        )
        probeReq.httpBody = try JSONEncoder().encode(payload)

        let data: Data
        let http: HTTPURLResponse
        do {
            let (raw, response) = try await session.data(for: probeReq)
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

        guard (200 ... 299).contains(http.statusCode) else {
            throw OpenAIDecisionsEngine.mapHTTPError(statusCode: http.statusCode, data: data)
        }

        let parsedItems = try OpenAIDecisionsEngine.parseRawDecisionItems(from: data)
        guard !parsedItems.isEmpty else {
            throw DecisionsAPIError.invalidResponse("端点返回 200 但未包含 answers 结果")
        }
        return "Gemini Decisions 连接正常（模型：\(modelName)）"
    }

    /// 构造批量问题数组（最高 1000 题）。
    public static func buildQuestions(
        from sceneGraph: ScreenSceneGraph,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [DecisionsQuestionItem] {
        OpenAIDecisionsEngine.buildQuestions(from: sceneGraph, maxQuestions: maxQuestions)
    }

    public static func batchedQuestions(
        from sceneGraph: ScreenSceneGraph,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [[DecisionsQuestionItem]] {
        OpenAIDecisionsEngine.batchedQuestions(from: sceneGraph, maxQuestions: maxQuestions)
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
        let batches: [[DecisionsQuestionItem]]
        if let projection, projection.hasDecisionContent {
            batches = OpenAIDecisionsEngine.batchedQuestions(
                from: projection,
                maxQuestions: Self.maxQuestionsPerRequest
            )
        } else {
            batches = Self.batchedQuestions(
                from: input.sceneGraph,
                maxQuestions: Self.maxQuestionsPerRequest
            )
        }
        guard !batches.isEmpty else { return }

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
        if let projection, projection.hasDecisionContent {
            promptText = AIProjection.formatDecisionsPrompt(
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

        let choiceCriteriaMap: [String: String] = Dictionary(
            uniqueKeysWithValues: OpenAIDecisionsEngine.choiceOptionSpecs.map { ($0.value, $0.description) }
        )
        let noulCriteriaMap: [String: String] = [
            "true": "需要打码以保护隐私或满足用户的打码要求",
            "false": "无需打码，保留原样",
        ]
        let url = Self.endpointURL(base: baseURL)

        for (batchIndex, questions) in batches.enumerated() {
            if Task.isCancelled { return }
            let expectedIDs = Set(questions.map(\.id))

            // 预脱敏 gate 失败时必须阻断整个远程调用，而不是仅移除图像后继续上传文本。
            guard let somImage = input.somImageProvider?() else {
                BlinkLog.redaction.error("gemini decisions request blocked: pre-redacted SoM image unavailable")
                continuation.yield(.degraded(.semanticError(message: DecisionsAPIError.preRedactionGateBlocked.localizedDescription)))
                return
            }

            let parts: [GeminiDecisionInputPart] = [
                .inlineData(
                    mimeType: "image/jpeg",
                    base64Data: somImage.jpegData.base64EncodedString()
                ),
                .text(promptText),
            ]

            var questionsMap: [String: GeminiDecisionQuestionPayload] = [:]
            questionsMap.reserveCapacity(questions.count)
            for item in questions {
                let isChoice = (item.type == "choice")
                questionsMap[item.id] = GeminiDecisionQuestionPayload(
                    type: isChoice ? "choice" : "noul",
                    instructions: item.question,
                    criteria: isChoice ? choiceCriteriaMap : noulCriteriaMap
                )
            }

            let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let payload = GeminiDecisionsRequestPayload(
                model: modelName,
                input: .parts(parts),
                questions: questionsMap
            )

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
                    BlinkLog.redaction.error("gemini decisions api http error \(http.statusCode): \(err.localizedDescription)")
                    if err == .rateLimited {
                        continuation.yield(.degraded(.rateLimitedOrBusy))
                    } else {
                        continuation.yield(.degraded(.semanticError(message: err.localizedDescription)))
                    }
                    return
                }

                if OpenAIDecisionsEngine.rawResponseHasTruncation(data) {
                    continuation.yield(.degraded(.semanticError(message: "Gemini 决策响应被截断，已保留当前结果，请重试")))
                    return
                }
                if let projection, projection.hasDecisionContent {
                    let env = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
                        data: data,
                        projection: projection,
                        expectedIDs: questions.compactMap { Int($0.id.trimmingCharacters(in: CharacterSet(charactersIn: "Ss"))) }
                    )
                    if !env.parseStatus.isUsable {
                        continuation.yield(.degraded(.semanticError(message: "Gemini 决策响应不完整或格式非法（批次 \(batchIndex + 1)/\(batches.count)）：\(OpenAIDecisionsEngine.describeParseStatus(env.parseStatus))")))
                        return
                    }
                    if !env.isEmpty {
                        continuation.yield(.envelope(env))
                    }
                } else {
                    let rawItems = try OpenAIDecisionsEngine.parseRawDecisionItems(from: data)
                    let coverage = OpenAIDecisionsEngine.validateRawAnswerCoverage(rawItems, expectedIDs: expectedIDs)
                    guard coverage.isUsable else {
                        continuation.yield(.degraded(.semanticError(message: "Gemini 决策响应未覆盖全部问题：\(OpenAIDecisionsEngine.describeParseStatus(coverage))")))
                        return
                    }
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
                return
            } catch {
                BlinkLog.redaction.error("gemini decisions api failed: \(error.localizedDescription)")
                continuation.yield(.degraded(.semanticError(message: error.localizedDescription)))
                return
            }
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

    /// 构造官方 Gemini Decisions REST 地址：`POST {baseURL}/decisions`（如 `https://generativelanguage.googleapis.com/v1beta/decisions`）。
    static func endpointURL(base: URL) -> URL {
        var raw = base.absoluteString
        while raw.hasSuffix("/") { raw.removeLast() }
        if raw.hasSuffix("/decisions") {
            return URL(string: raw) ?? base
        }
        return OpenAICompatibleEngine.endpointURL(base: base, pathComponent: "decisions")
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

// MARK: - Gemini POST /v1beta/decisions 官方请求 DTO

private struct GeminiDecisionsRequestPayload: Encodable {
    let model: String
    let input: GeminiDecisionsInput
    let questions: [String: GeminiDecisionQuestionPayload]
}

private enum GeminiDecisionsInput: Encodable {
    case string(String)
    case parts([GeminiDecisionInputPart])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(text):
            try container.encode(text)
        case let .parts(parts):
            try container.encode(parts)
        }
    }
}

private enum GeminiDecisionInputPart: Encodable {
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

private struct GeminiDecisionQuestionPayload: Encodable {
    let type: String
    let instructions: String
    let criteria: [String: String]?
}
