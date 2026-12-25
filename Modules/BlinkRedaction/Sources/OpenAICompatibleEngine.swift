import Foundation
import BlinkCore
import OSLog

/// OpenAI 兼容 API 调用错误（所有错误描述严禁包含 API Key）。
public enum OpenAICompatibleError: LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case unauthorized
    case rateLimited
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(reason):
            return reason
        case .unauthorized:
            return "API 鉴权失败（401/403），请检查 Keychain 中配置的 API Key"
        case .rateLimited:
            return "OpenAI 兼容端点触发频率限制（429），请稍后重试"
        case let .httpError(statusCode, message):
            return message.isEmpty ? "端点返回 HTTP \(statusCode)" : "端点返回 HTTP \(statusCode)：\(message)"
        case let .invalidResponse(detail):
            return "端点响应解析失败：\(detail)"
        case let .networkError(detail):
            return "网络请求失败：\(detail)"
        }
    }
}

/// 基于纯 `URLSession` 的 OpenAI 兼容 API 语义打码与极简节点决策引擎（支持 Ollama、LM Studio 及任意 `/v1/chat/completions` 兼容服务）。
public final class OpenAICompatibleEngine: ReportingSemanticRedactionEngine, SemanticDecisionEngine, Sendable {
    public let id: EngineID = .openAICompatible
    public let requiresSoMImage: Bool = false

    private let configProvider: @Sendable () async -> OpenAICompatibleConfig
    private let secretStore: any SecretStoring
    private let secretAccount: String
    private let session: URLSession
    private let chunkTokenBudget: Int
    private let maxOutputTokens: Int
    private let maxConcurrentChunks: Int

    public init(
        configProvider: @escaping @Sendable () async -> OpenAICompatibleConfig = { .default },
        secretStore: any SecretStoring = KeychainSecretStore(),
        secretAccount: String = KeychainSecretStore.openAIAPIKeyAccount,
        session: URLSession = .shared,
        chunkTokenBudget: Int = 2400,
        maxOutputTokens: Int = 512,
        maxConcurrentChunks: Int = 2
    ) {
        self.configProvider = configProvider
        self.secretStore = secretStore
        self.secretAccount = secretAccount
        self.session = session
        self.chunkTokenBudget = max(256, chunkTokenBudget)
        self.maxOutputTokens = max(128, maxOutputTokens)
        self.maxConcurrentChunks = max(1, min(maxConcurrentChunks, 2))
    }

    public func detailedAvailability() async -> DetailedEngineAvailability {
        let config = await configProvider()
        return Self.evaluateAvailability(for: config)
    }

    /// 供 `SemanticEngineRouter` 按本次请求动态配置评估可用性。
    public func detailedAvailability(using overrideConfig: OpenAICompatibleConfig?) async -> DetailedEngineAvailability {
        let config: OpenAICompatibleConfig
        if let overrideConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        return Self.evaluateAvailability(for: config)
    }

    public func availability() async -> EngineAvailability {
        await detailedAvailability().engineAvailability
    }

    public func prewarm() async {
        // HTTP 端点无需本地内存预热。
    }

    public func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error> {
        let eventStream = analyzeWithEvents(input)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in eventStream {
                        if case let .findings(batch) = event, !batch.isEmpty {
                            continuation.yield(batch)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func analyzeWithEvents(_ input: SemanticInput) -> AsyncThrowingStream<SemanticEngineEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeAnalysis(input: input, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executeNodeDecisions(input: input, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - 节点与分组 JSON 决策推理执行（端点能力协商 + 动态 max_tokens + 思考预算自愈）

    private enum DecisionChunkOutcome: Sendable {
        case decisions([NodeDecision])
        case envelope(ParsedDecisionEnvelope)
        case cancelled
        case degraded(DegradeReason)
    }

    private func executeNodeDecisions(
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        // 新架构优先路径：基于纯图关系还原的 `AIProjection` + 英文分组 JSON + 端点逐级协商。
        if let projection = input.aiProjection, projection.hasDecisionContent {
            await executeProjectionDecisions(
                projection: projection,
                input: input,
                continuation: continuation
            )
            return
        }

        guard !input.sceneGraph.candidatesByID.isEmpty else { return }

        let config: OpenAICompatibleConfig
        if let overrideConfig = input.openAIConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        if case let .unavailable(reason) = Self.evaluateAvailability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }

        let baseURL: URL
        do {
            baseURL = try Self.validatedBaseURL(from: config.baseURL)
        } catch {
            continuation.yield(.degraded(.aiUnavailable(message: error.localizedDescription)))
            return
        }

        let apiKey: String?
        do {
            apiKey = try secretStore.loadAPIKey(account: secretAccount)
        } catch {
            BlinkLog.redaction.error("failed to load api key from keychain: \(error.localizedDescription)")
            apiKey = nil
        }

        let chunks = SceneGraphChunker.makeChunks(
            sceneGraph: input.sceneGraph,
            maxTokensPerChunk: chunkTokenBudget
        )
        guard !chunks.isEmpty else { return }

        let completionsURL = Self.endpointURL(base: baseURL, pathComponent: "chat/completions")
        let systemPrompt = StructuredPromptSerializer.compactDecisionSystemInstructions
        let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeout = TimeInterval(max(5, config.timeoutSeconds))

        if chunks.count == 1, let onlyChunk = chunks.first {
            if Task.isCancelled { return }
            let userPrompt = StructuredPromptSerializer.formatDecisionPrompt(
                prompt: input.prompt,
                sceneText: onlyChunk.text,
                allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
            )
            let outcome = await executeSingleDecisionChunk(
                url: completionsURL,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                apiKey: apiKey,
                timeout: timeout,
                candidateCount: onlyChunk.candidateNodeIDs.count
            )
            switch outcome {
            case let .decisions(batch):
                if !batch.isEmpty {
                    continuation.yield(.decisions(batch))
                }
            case let .envelope(env):
                if !env.parseStatus.isUsable {
                    continuation.yield(.degraded(.semanticError(message: "AI 决策响应无效：\(Self.describeParseStatus(env.parseStatus))")))
                    return
                }
                if !env.isEmpty {
                    continuation.yield(.envelope(env))
                }
            case .cancelled:
                return
            case let .degraded(reason):
                continuation.yield(.degraded(reason))
            }
            return
        }

        let concurrencyLimit = min(maxConcurrentChunks, chunks.count)
        await withTaskGroup(of: DecisionChunkOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < chunks.count else { return }
                let chunk = chunks[nextIndex]
                nextIndex += 1
                let userPrompt = StructuredPromptSerializer.formatDecisionPrompt(
                    prompt: input.prompt,
                    sceneText: chunk.text,
                    allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
                )
                let count = chunk.candidateNodeIDs.count
                group.addTask {
                    await self.executeSingleDecisionChunk(
                        url: completionsURL,
                        modelName: modelName,
                        systemPrompt: systemPrompt,
                        userPrompt: userPrompt,
                        apiKey: apiKey,
                        timeout: timeout,
                        candidateCount: count
                    )
                }
            }

            for _ in 0 ..< concurrencyLimit {
                enqueueNext()
            }

            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                switch outcome {
                case let .decisions(batch):
                    if !batch.isEmpty {
                        continuation.yield(.decisions(batch))
                    }
                    enqueueNext()
                case let .envelope(env):
                    if !env.parseStatus.isUsable {
                        continuation.yield(.degraded(.semanticError(message: "AI 决策响应无效：\(Self.describeParseStatus(env.parseStatus))")))
                        group.cancelAll()
                        return
                    }
                    if !env.isEmpty {
                        continuation.yield(.envelope(env))
                    }
                    enqueueNext()
                case .cancelled:
                    group.cancelAll()
                    return
                case let .degraded(reason):
                    continuation.yield(.degraded(reason))
                    group.cancelAll()
                    return
                }
            }
        }
    }

    private func executeProjectionDecisions(
        projection: AIProjection,
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        let config: OpenAICompatibleConfig
        if let overrideConfig = input.openAIConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        if case let .unavailable(reason) = Self.evaluateAvailability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }

        let baseURL: URL
        do {
            baseURL = try Self.validatedBaseURL(from: config.baseURL)
        } catch {
            continuation.yield(.degraded(.aiUnavailable(message: error.localizedDescription)))
            return
        }

        let apiKey: String?
        do {
            apiKey = try secretStore.loadAPIKey(account: secretAccount)
        } catch {
            BlinkLog.redaction.error("failed to load api key from keychain: \(error.localizedDescription)")
            apiKey = nil
        }

        let chunks = projection.makeChunks(maxTokensPerChunk: chunkTokenBudget)
        guard !chunks.isEmpty else { return }

        let completionsURL = Self.endpointURL(base: baseURL, pathComponent: "chat/completions")
        let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeout = TimeInterval(max(5, config.timeoutSeconds))
        let cacheKey = EndpointCapabilityCache.Key(baseURL: baseURL, modelName: modelName)

        let concurrencyLimit = min(maxConcurrentChunks, chunks.count)
        await withTaskGroup(of: DecisionChunkOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < chunks.count else { return }
                let chunk = chunks[nextIndex]
                nextIndex += 1
                let userPrompt = AIProjection.formatUserPrompt(
                    prompt: input.prompt,
                    chunkText: chunk.text,
                    allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
                )
                let decisionItemCount = chunk.slotIDs.count + chunk.lineIndices.count
                group.addTask {
                    await self.executeSingleProjectionChunk(
                        url: completionsURL,
                        cacheKey: cacheKey,
                        modelName: modelName,
                        userPrompt: userPrompt,
                        decisionItemCount: decisionItemCount,
                        // chunk.lineIndices 包含结构投影的语境行；只有 rawFallbackLineIndices 才是需要模型回答的原始后备行。
                        expectedIDs: Set(chunk.slotIDs).union(
                            chunk.lineIndices.filter(projection.rawFallbackLineIndices.contains).map {
                                AIInputCompletenessValidator.rawLineID(for: $0)
                            }
                        ),
                        apiKey: apiKey,
                        timeout: timeout
                    )
                }
            }

            for _ in 0 ..< concurrencyLimit {
                enqueueNext()
            }

            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                switch outcome {
                case let .envelope(env):
                    if !env.parseStatus.isUsable {
                        continuation.yield(.degraded(.semanticError(message: "AI 决策响应无效：\(Self.describeParseStatus(env.parseStatus))")))
                        group.cancelAll()
                        return
                    }
                    if !env.isEmpty {
                        continuation.yield(.envelope(env))
                    }
                    enqueueNext()
                case let .decisions(batch):
                    if !batch.isEmpty {
                        continuation.yield(.decisions(batch))
                    }
                    enqueueNext()
                case .cancelled:
                    group.cancelAll()
                    return
                case let .degraded(reason):
                    continuation.yield(.degraded(reason))
                    group.cancelAll()
                    return
                }
            }
        }
    }

    private func executeSingleProjectionChunk(
        url: URL,
        cacheKey: EndpointCapabilityCache.Key,
        modelName: String,
        userPrompt: String,
        decisionItemCount: Int,
        expectedIDs: Set<Int>,
        apiKey: String?,
        timeout: TimeInterval
    ) async -> DecisionChunkOutcome {
        if Task.isCancelled { return .cancelled }

        let dynamicMaxTokens = Self.projectionDecisionMaxTokens(
            decisionItemCount: decisionItemCount
        )
        // 每次调用从严格档位开始协商，避免进程级能力缓存让同端点同模型的另一请求跳过完整性约束。
        var formatTier = EndpointResponseFormatTier.jsonSchemaStrict
        var thinkingMode = await EndpointCapabilityCache.shared.thinkingMode(for: cacheKey)
        var rejectedThinkingMode: EndpointThinkingMode?
        var exhaustedThinkingMode: EndpointThinkingMode?
        var triedStandardThinkingAfterRejection = false

        // 逐级协商 response_format（json_schema → json_object → none）并在思考耗尽预算时关闭思考重试 1 次。
        var retriedThinkingExhaustion = false
        while true {
            if Task.isCancelled { return .cancelled }
            do {
                let effectiveUserPrompt = (thinkingMode == .noThinkSuffix)
                    ? "\(userPrompt)\n/no_think"
                    : userPrompt

                let result = try await sendNegotiatedChatCompletion(
                    url: url,
                    modelName: modelName,
                    systemPrompt: AIProjection.systemInstructions,
                    userPrompt: effectiveUserPrompt,
                    apiKey: apiKey,
                    timeout: timeout,
                    formatTier: formatTier,
                    thinkingMode: thinkingMode,
                    maxTokens: dynamicMaxTokens
                )

                // 检测推理/思考模型耗尽输出预算导致 content 为空的情况。
                if result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   result.finishReason == "length" || result.hasReasoningContent,
                   !retriedThinkingExhaustion
                {
                    retriedThinkingExhaustion = true
                    await EndpointCapabilityCache.shared.rejectThinkingMode(thinkingMode, for: cacheKey)
                    let candidateMode = await EndpointCapabilityCache.shared.nextThinkingMode(after: nil, for: cacheKey)
                    guard let candidateMode, candidateMode != thinkingMode else {
                        return .degraded(.semanticError(message: "思考预算耗尽且无可用的降级模式"))
                    }
                    exhaustedThinkingMode = thinkingMode
                    thinkingMode = candidateMode
                    await EndpointCapabilityCache.shared.setThinkingMode(candidateMode, for: cacheKey)
                    BlinkLog.redaction.info("openai-compatible exhausted token budget in thinking, retrying with thinking control")
                    continue
                }

                let trimmedContent = result.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if result.finishReason?.lowercased() == "length" {
                    return .degraded(.semanticError(message: "AI 输出达到 token 上限，决策结果被截断，请缩短选区或减少节点后重试"))
                }
                guard !trimmedContent.isEmpty else {
                    return .degraded(.semanticError(message: "AI 端点返回空响应，无法确认是否无敏感内容"))
                }
                await EndpointCapabilityCache.shared.markThinkingModeSucceeded(thinkingMode, for: cacheKey)
                let envelope = DecisionEnvelopeParser.parse(result.content)
                // 兼容端点即使降级到无 Structured Outputs，也不能把缺项或重复答案静默当作无命中。
                let reconciled = DecisionEnvelopeParser.reconcile(
                    envelope,
                    expectedIDs: expectedIDs,
                    requireComplete: true
                )
                return .envelope(reconciled)
            } catch let OpenAICompatibleError.httpError(statusCode, message) where statusCode == 400 || statusCode == 422 {
                let loweredMessage = message.lowercased()
                let rejectsThinkingParameter = loweredMessage.contains("thinking")
                    || loweredMessage.contains("reasoning")
                    || loweredMessage.contains("chat_template_kwargs")
                let rejectsResponseFormat = loweredMessage.contains("response_format")
                let shouldNegotiateThinking = thinkingMode != .standard
                    && (rejectsThinkingParameter || !rejectsResponseFormat)
                // 优先降级思考控制参数，再逐级降级 response_format。
                if shouldNegotiateThinking,
                   let nextMode = await EndpointCapabilityCache.shared.nextThinkingMode(after: thinkingMode, for: cacheKey)
                {
                    rejectedThinkingMode = thinkingMode
                    thinkingMode = nextMode
                    await EndpointCapabilityCache.shared.setThinkingMode(nextMode, for: cacheKey)
                    continue
                }
                if (formatTier != .none || rejectsResponseFormat),
                   let fallbackTier = formatTier.nextFallback
                {
                    formatTier = fallbackTier
                    continue
                }
                if thinkingMode != .standard,
                   rejectedThinkingMode != nil || exhaustedThinkingMode != nil,
                   !triedStandardThinkingAfterRejection
                {
                    triedStandardThinkingAfterRejection = true
                    thinkingMode = .standard
                    await EndpointCapabilityCache.shared.setThinkingMode(.standard, for: cacheKey)
                    continue
                }
                return .degraded(.semanticError(message: "端点返回 HTTP \(statusCode)"))
            } catch is CancellationError {
                return .cancelled
            } catch let urlError as URLError where urlError.code == .cancelled {
                return .cancelled
            } catch let urlError as URLError where urlError.code == .timedOut {
                BlinkLog.redaction.warning("openai-compatible projection decision timed out")
                return .degraded(.timeout)
            } catch OpenAICompatibleError.rateLimited {
                return .degraded(.rateLimitedOrBusy)
            } catch let error as OpenAICompatibleError {
                BlinkLog.redaction.error("openai-compatible projection inference failed: \(error.localizedDescription)")
                return .degraded(.semanticError(message: error.localizedDescription))
            } catch {
                BlinkLog.redaction.error("openai-compatible projection parse failed: \(error.localizedDescription)")
                return .degraded(.semanticError(message: error.localizedDescription))
            }
        }
    }

    private func executeSingleDecisionChunk(
        url: URL,
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        apiKey: String?,
        timeout: TimeInterval,
        candidateCount: Int
    ) async -> DecisionChunkOutcome {
        if Task.isCancelled { return .cancelled }
        let dynamicMaxTokens = min(512, max(160, 96 + 6 * candidateCount))
        do {
            let content = try await sendChatCompletion(
                url: url,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                apiKey: apiKey,
                timeout: timeout,
                includeResponseFormat: false,
                maxTokensOverride: dynamicMaxTokens
            )
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return .degraded(.semanticError(message: "AI 端点返回空响应，无法确认是否无敏感内容"))
            }
            let parsed = CompactDecisionParser.parse(content)
            if parsed.isEmpty,
               !["none", "null", "无", "[]", "{}"].contains(trimmed.lowercased())
            {
                return .degraded(.semanticError(message: "AI 节点决策输出无法解析"))
            }
            return .decisions(parsed)
        } catch is CancellationError {
            return .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .cancelled
        } catch let urlError as URLError where urlError.code == .timedOut {
            BlinkLog.redaction.warning("openai-compatible decision request timed out")
            return .degraded(.timeout)
        } catch OpenAICompatibleError.rateLimited {
            return .degraded(.rateLimitedOrBusy)
        } catch let error as OpenAICompatibleError {
            BlinkLog.redaction.error("openai-compatible decision inference failed: \(error.localizedDescription)")
            return .degraded(.semanticError(message: error.localizedDescription))
        } catch {
            BlinkLog.redaction.error("openai-compatible decision parse failed: \(error.localizedDescription)")
            return .degraded(.semanticError(message: error.localizedDescription))
        }
    }

    // MARK: - 连通性测试与模型枚举（供设置页一键校验）

    /// 测试指定 OpenAI 兼容端点连通性，优先请求 `GET /models` 返回可用模型名列表；
    /// 若服务端未实现 `/models`（404/405/501）且已填写模型名，则自动降级执行一次最小 `/chat/completions` 探测。
    public func testConnection(
        config: OpenAICompatibleConfig,
        apiKey: String?
    ) async throws -> [String] {
        try await Self.testConnection(config: config, apiKey: apiKey, session: session)
    }

    public static func testConnection(
        config: OpenAICompatibleConfig,
        apiKey: String?,
        session: URLSession = .shared
    ) async throws -> [String] {
        let baseURL = try validatedBaseURL(from: config.baseURL)
        let modelsURL = endpointURL(base: baseURL, pathComponent: "models")
        let effectiveTimeout = TimeInterval(max(5, min(config.timeoutSeconds, 20)))

        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = effectiveTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthorizationHeader(to: &request, apiKey: apiKey)

        let data: Data
        let httpResponse: HTTPURLResponse
        do {
            let (rawData, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OpenAICompatibleError.invalidResponse("non-http response")
            }
            data = rawData
            httpResponse = http
        } catch let error as OpenAICompatibleError {
            throw error
        } catch {
            throw OpenAICompatibleError.networkError(error.localizedDescription)
        }

        if (200 ... 299).contains(httpResponse.statusCode) {
            return parseModelIDs(from: data)
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            throw OpenAICompatibleError.unauthorized
        }

        // 部分精简代理未暴露 /models，若用户已提供模型名则降级到最小 chat/completions 探测。
        let trimmedModel = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if [404, 405, 501].contains(httpResponse.statusCode), !trimmedModel.isEmpty {
            try await probeMinimalCompletion(
                baseURL: baseURL,
                modelName: trimmedModel,
                apiKey: apiKey,
                timeout: effectiveTimeout,
                session: session
            )
            return [trimmedModel]
        }

        throw mapHTTPError(statusCode: httpResponse.statusCode, data: data)
    }

    // MARK: - 核心推理执行

    static func describeParseStatus(_ status: DecisionParseStatus) -> String {
        switch status {
        case .complete, .noFindings:
            return "完整"
        case let .invalid(message):
            return message
        case .truncated:
            return "输出被截断"
        case let .incomplete(_, missingIDs, duplicateIDs):
            if !duplicateIDs.isEmpty { return "存在重复答案 \(duplicateIDs.sorted())" }
            if !missingIDs.isEmpty { return "缺少答案 \(missingIDs.sorted())" }
            return "答案不完整"
        }
    }

    private func executeAnalysis(
        input: SemanticInput,
        continuation: AsyncThrowingStream<SemanticEngineEvent, Error>.Continuation
    ) async {
        guard !input.lines.isEmpty else { return }

        let config: OpenAICompatibleConfig
        if let overrideConfig = input.openAIConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        if case let .unavailable(reason) = Self.evaluateAvailability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }

        let baseURL: URL
        do {
            baseURL = try Self.validatedBaseURL(from: config.baseURL)
        } catch {
            continuation.yield(.degraded(.aiUnavailable(message: error.localizedDescription)))
            return
        }

        let apiKey: String?
        do {
            apiKey = try secretStore.loadAPIKey(account: secretAccount)
        } catch {
            BlinkLog.redaction.error("failed to load api key from keychain: \(error.localizedDescription)")
            apiKey = nil
        }

        let chunks = SemanticChunker.makeChunks(
            lines: input.lines,
            maxTokensPerChunk: chunkTokenBudget,
            overlapLines: 1
        )
        let completionsURL = Self.endpointURL(base: baseURL, pathComponent: "chat/completions")
        let systemPrompt = Self.buildSystemInstructions(from: input.prompt)
        let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeout = TimeInterval(max(5, config.timeoutSeconds))

        let formatTracker = ResponseFormatTracker()

        if chunks.count == 1, let onlyChunk = chunks.first {
            if Task.isCancelled { return }
            let userPrompt = SemanticPromptBuilder.formatChunkPrompt(prompt: input.prompt, lines: onlyChunk)
            let outcome = await executeSingleChunk(
                url: completionsURL,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                apiKey: apiKey,
                timeout: timeout,
                formatTracker: formatTracker
            )
            switch outcome {
            case let .findings(findings):
                if !findings.isEmpty {
                    continuation.yield(.findings(findings))
                }
            case .cancelled:
                return
            case let .degraded(reason):
                continuation.yield(.degraded(reason))
            }
            return
        }

        // 多分块场景：启用最多 2 路受控并发，完成即流式 yield，遇到致命降级或取消立即中止剩余任务。
        let concurrencyLimit = min(maxConcurrentChunks, chunks.count)
        await withTaskGroup(of: ChunkExecutionOutcome.self) { group in
            var nextChunkIndex = 0

            func enqueueNextChunk() {
                guard nextChunkIndex < chunks.count else { return }
                let chunk = chunks[nextChunkIndex]
                nextChunkIndex += 1
                let userPrompt = SemanticPromptBuilder.formatChunkPrompt(prompt: input.prompt, lines: chunk)
                group.addTask {
                    await self.executeSingleChunk(
                        url: completionsURL,
                        modelName: modelName,
                        systemPrompt: systemPrompt,
                        userPrompt: userPrompt,
                        apiKey: apiKey,
                        timeout: timeout,
                        formatTracker: formatTracker
                    )
                }
            }

            for _ in 0 ..< concurrencyLimit {
                enqueueNextChunk()
            }

            while let outcome = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                switch outcome {
                case let .findings(findings):
                    if !findings.isEmpty {
                        continuation.yield(.findings(findings))
                    }
                    enqueueNextChunk()
                case .cancelled:
                    group.cancelAll()
                    return
                case let .degraded(reason):
                    continuation.yield(.degraded(reason))
                    group.cancelAll()
                    return
                }
            }
        }
    }

    private enum ChunkExecutionOutcome: Sendable {
        case findings([SemanticFinding])
        case cancelled
        case degraded(DegradeReason)
    }

    private actor ResponseFormatTracker {
        private var preferJSON = true

        func shouldPreferJSON() -> Bool {
            preferJSON
        }

        func disableJSONPreference() {
            preferJSON = false
        }
    }

    private func executeSingleChunk(
        url: URL,
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        apiKey: String?,
        timeout: TimeInterval,
        formatTracker: ResponseFormatTracker
    ) async -> ChunkExecutionOutcome {
        if Task.isCancelled { return .cancelled }
        let preferJSON = await formatTracker.shouldPreferJSON()

        do {
            let (content, usedFormat) = try await requestChunkCompletion(
                url: url,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                apiKey: apiKey,
                timeout: timeout,
                preferJSONResponseFormat: preferJSON
            )
            if !usedFormat {
                await formatTracker.disableJSONPreference()
            }
            let findings = try SemanticResponseParser.parse(content)
            return .findings(findings)
        } catch is CancellationError {
            return .cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            return .cancelled
        } catch let urlError as URLError where urlError.code == .timedOut {
            BlinkLog.redaction.warning("openai-compatible request timed out")
            return .degraded(.timeout)
        } catch OpenAICompatibleError.rateLimited {
            return .degraded(.rateLimitedOrBusy)
        } catch let error as OpenAICompatibleError {
            BlinkLog.redaction.error("openai-compatible inference failed: \(error.localizedDescription)")
            return .degraded(.semanticError(message: error.localizedDescription))
        } catch {
            BlinkLog.redaction.error("openai-compatible response parse failed: \(error.localizedDescription)")
            return .degraded(.semanticError(message: error.localizedDescription))
        }
    }

    private func requestChunkCompletion(
        url: URL,
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        apiKey: String?,
        timeout: TimeInterval,
        preferJSONResponseFormat: Bool
    ) async throws -> (content: String, usedResponseFormat: Bool) {
        do {
            let content = try await sendChatCompletion(
                url: url,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                apiKey: apiKey,
                timeout: timeout,
                includeResponseFormat: preferJSONResponseFormat
            )
            return (content, preferJSONResponseFormat)
        } catch let OpenAICompatibleError.httpError(statusCode, message)
            where preferJSONResponseFormat && (statusCode == 400 || statusCode == 422)
        {
            BlinkLog.redaction.info("openai-compatible endpoint rejected response_format (\(statusCode): \(message)), retrying without response_format")
            let content = try await sendChatCompletion(
                url: url,
                modelName: modelName,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                apiKey: apiKey,
                timeout: timeout,
                includeResponseFormat: false
            )
            return (content, false)
        }
    }

    private struct NegotiatedCompletionResult: Sendable {
        let content: String
        let finishReason: String?
        let hasReasoningContent: Bool
    }

    private func sendNegotiatedChatCompletion(
        url: URL,
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        apiKey: String?,
        timeout: TimeInterval,
        formatTier: EndpointResponseFormatTier,
        thinkingMode: EndpointThinkingMode,
        maxTokens: Int
    ) async throws -> NegotiatedCompletionResult {
        let payload = Self.makeNegotiatedPayload(
            modelName: modelName,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            formatTier: formatTier,
            thinkingMode: thinkingMode,
            maxTokens: maxTokens
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyAuthorizationHeader(to: &request, apiKey: apiKey)
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OpenAICompatibleError.invalidResponse("non-http response")
        }
        guard (200 ... 299).contains(httpResponse.statusCode) else {
            throw Self.mapHTTPError(statusCode: httpResponse.statusCode, data: data)
        }

        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw OpenAICompatibleError.invalidResponse(error.localizedDescription)
        }
        guard let choice = decoded.choices.first else {
            throw OpenAICompatibleError.invalidResponse("choices is empty")
        }
        let content = choice.message.content?.joinedText ?? ""
        let hasReasoning = !(choice.message.reasoningContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return NegotiatedCompletionResult(
            content: content,
            finishReason: choice.finishReason,
            hasReasoningContent: hasReasoning
        )
    }

    /// 构造分组 JSON 决策请求载荷；抽为纯函数以便验证思考控制参数不会再次发错。
    static func makeNegotiatedPayload(
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        formatTier: EndpointResponseFormatTier,
        thinkingMode: EndpointThinkingMode,
        maxTokens: Int
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "model": modelName,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt],
            ],
            "temperature": 0,
            "max_tokens": maxTokens,
        ]

        switch formatTier {
        case .jsonSchemaStrict:
            payload["response_format"] = Self.groupedDecisionsStrictJSONSchemaResponseFormat()
        case .jsonObject:
            payload["response_format"] = ["type": "json_object"]
        case .none:
            break
        }

        switch thinkingMode {
        case .standard, .noThinkSuffix:
            break
        case .reasoningEffortLow:
            payload["reasoning_effort"] = "low"
        case .openRouterReasoningLow:
            payload["reasoning"] = ["effort": "low"]
        case .disabledThinking:
            payload["thinking"] = ["type": "disabled"]
        case .chatTemplateDisableThinking:
            payload["chat_template_kwargs"] = ["enable_thinking": false]
        }
        return payload
    }

    /// 输出预算同时计入普通槽位与原始后备行，避免仅含遗漏行的分块被过度截断。
    static func projectionDecisionMaxTokens(decisionItemCount: Int) -> Int {
        min(1024, max(160, 96 + 8 * max(0, decisionItemCount)))
    }

    /// 构造 OpenAI Structured Outputs `strict: true` 的分组 JSON Schema。
    private static func groupedDecisionsStrictJSONSchemaResponseFormat() -> [String: Any] {
        let intArray: [String: Any] = ["type": "array", "items": ["type": "integer"]]
        let spanItem: [String: Any] = [
            "type": "object",
            "properties": [
                "id": ["type": "integer"],
                "text": ["type": "string"],
                "type": [
                    "type": "string",
                    "enum": [
                        "person_name", "phone", "email", "address", "id_number",
                        "account", "money", "credential", "internal_host", "organization", "other",
                    ],
                ],
            ],
            "required": ["id", "text", "type"],
            "additionalProperties": false,
        ]
        let properties: [String: Any] = [
            "person_name": intArray,
            "phone": intArray,
            "email": intArray,
            "address": intArray,
            "id_number": intArray,
            "account": intArray,
            "money": intArray,
            "credential": intArray,
            "internal_host": intArray,
            "organization": intArray,
            "face_or_qr": intArray,
            "other": intArray,
            "spans": ["type": "array", "items": spanItem],
            "columns": ["type": "array", "items": ["type": "string"]],
            "keep": intArray,
        ]
        let schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "required": Array(properties.keys).sorted(),
            "additionalProperties": false,
        ]
        return [
            "type": "json_schema",
            "json_schema": [
                "name": "blink_redaction_decisions",
                "strict": true,
                "schema": schema,
            ],
        ]
    }

    private func sendChatCompletion(
        url: URL,
        modelName: String,
        systemPrompt: String,
        userPrompt: String,
        apiKey: String?,
        timeout: TimeInterval,
        includeResponseFormat: Bool,
        maxTokensOverride: Int? = nil
    ) async throws -> String {
        let body = ChatCompletionRequest(
            model: modelName,
            messages: [
                ChatMessage(role: "system", content: systemPrompt),
                ChatMessage(role: "user", content: userPrompt),
            ],
            temperature: 0,
            maxTokens: maxTokensOverride ?? maxOutputTokens,
            responseFormat: includeResponseFormat ? ResponseFormat(type: "json_object") : nil
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyAuthorizationHeader(to: &request, apiKey: apiKey)
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OpenAICompatibleError.invalidResponse("non-http response")
        }

        guard (200 ... 299).contains(httpResponse.statusCode) else {
            throw Self.mapHTTPError(statusCode: httpResponse.statusCode, data: data)
        }

        return try Self.extractCompletionContent(from: data)
    }

    // MARK: - 请求与响应编解码辅助

    static func evaluateAvailability(for config: OpenAICompatibleConfig) -> DetailedEngineAvailability {
        let trimmedBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBase.isEmpty else {
            return .unavailable(.aiUnavailable(message: "尚未配置 OpenAI 兼容端点地址，请在设置 → AI 与预设中填写"))
        }
        do {
            _ = try validatedBaseURL(from: trimmedBase)
        } catch {
            return .unavailable(.aiUnavailable(message: "OpenAI 兼容端点 URL 格式无效，请检查设置"))
        }
        let trimmedModel = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            return .unavailable(.aiUnavailable(message: "尚未选择 OpenAI 兼容模型名称，请在设置 → AI 与预设中配置"))
        }
        return .available
    }

    static func buildSystemInstructions(from prompt: ResolvedPrompt) -> String {
        "\(prompt.instructions)\n\n\(SemanticResponseParser.jsonOutputFormatInstruction)"
    }

    static func validatedBaseURL(from raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            throw OpenAICompatibleError.invalidConfiguration("无效的 API 基础地址：\(trimmed)")
        }
        return url
    }

    static func endpointURL(base: URL, pathComponent: String) -> URL {
        var raw = base.absoluteString
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        let cleanPath = pathComponent.hasPrefix("/") ? String(pathComponent.dropFirst()) : pathComponent
        return URL(string: "\(raw)/\(cleanPath)") ?? base.appendingPathComponent(cleanPath)
    }

    private static func applyAuthorizationHeader(to request: inout URLRequest, apiKey: String?) {
        guard let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return
        }
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
    }

    private static func probeMinimalCompletion(
        baseURL: URL,
        modelName: String,
        apiKey: String?,
        timeout: TimeInterval,
        session: URLSession
    ) async throws {
        struct ProbePayload: Encodable {
            let model: String
            let messages: [ChatMessage]
            let max_tokens: Int
        }

        let url = endpointURL(base: baseURL, pathComponent: "chat/completions")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthorizationHeader(to: &request, apiKey: apiKey)
        request.httpBody = try JSONEncoder().encode(
            ProbePayload(
                model: modelName,
                messages: [ChatMessage(role: "user", content: "ping")],
                max_tokens: 1
            )
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OpenAICompatibleError.invalidResponse("non-http response")
        }
        guard (200 ... 299).contains(http.statusCode) else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
    }

    static func parseModelIDs(from data: Data) -> [String] {
        struct ModelsEnvelope: Decodable {
            struct ModelItem: Decodable {
                let id: String
            }
            let data: [ModelItem]?
        }
        struct OllamaTagsEnvelope: Decodable {
            struct OllamaModel: Decodable {
                let name: String
            }
            let models: [OllamaModel]?
        }

        var ids: [String] = []
        if let openAI = try? JSONDecoder().decode(ModelsEnvelope.self, from: data), let list = openAI.data {
            ids = list.map(\.id)
        } else if let ollama = try? JSONDecoder().decode(OllamaTagsEnvelope.self, from: data), let list = ollama.models {
            ids = list.map(\.name)
        }

        var seen: Set<String> = []
        return ids
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .sorted()
    }

    static func extractCompletionContent(from data: Data) throws -> String {
        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw OpenAICompatibleError.invalidResponse(error.localizedDescription)
        }

        guard let choice = decoded.choices.first else {
            throw OpenAICompatibleError.invalidResponse("choices is empty")
        }
        if let reason = choice.finishReason?.lowercased(),
           ["length", "max_tokens", "max_output_tokens"].contains(reason)
        {
            throw OpenAICompatibleError.invalidResponse("assistant output was truncated (finish_reason=\(reason))")
        }
        if let content = choice.message.content?.joinedText,
           !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return content
        }
        throw OpenAICompatibleError.invalidResponse("assistant message content is empty")
    }

    private static func mapHTTPError(statusCode: Int, data: Data) -> OpenAICompatibleError {
        if statusCode == 401 || statusCode == 403 {
            return .unauthorized
        }
        if statusCode == 429 {
            return .rateLimited
        }

        struct ErrorEnvelope: Decodable {
            struct Detail: Decodable {
                let message: String?
            }
            let error: Detail?
            let message: String?
        }

        let message: String
        if let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) {
            message = envelope.error?.message ?? envelope.message ?? ""
        } else if let raw = String(data: data, encoding: .utf8) {
            message = String(raw.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            message = ""
        }
        return .httpError(statusCode: statusCode, message: message)
    }
}

// MARK: - OpenAI Chat Completions 内部 DTO

private struct ChatMessage: Encodable {
    let role: String
    let content: String
}

private struct ResponseFormat: Encodable {
    let type: String
}

private struct ChatCompletionRequest: Encodable {
    let model: String
    let messages: [ChatMessage]
    let temperature: Double
    let maxTokens: Int
    let responseFormat: ResponseFormat?

    private enum CodingKeys: String, CodingKey {
        case model
        case messages
        case temperature
        case maxTokens = "max_tokens"
        case responseFormat = "response_format"
    }
}

private struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        let message: AssistantMessage
        let finishReason: String?

        private enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    struct AssistantMessage: Decodable {
        let content: MessageContent?
        let reasoningContent: String?

        private enum CodingKeys: String, CodingKey {
            case content
            case reasoningContent = "reasoning_content"
        }
    }

    enum MessageContent: Decodable {
        case text(String)
        case parts([ContentPart])

        struct ContentPart: Decodable {
            let type: String?
            let text: String?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                self = .text(str)
            } else if let arr = try? container.decode([ContentPart].self) {
                self = .parts(arr)
            } else {
                self = .text("")
            }
        }

        var joinedText: String {
            switch self {
            case let .text(str):
                return str
            case let .parts(parts):
                return parts.compactMap(\.text).joined()
            }
        }
    }

    let choices: [Choice]
}
