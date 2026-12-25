import Foundation
import BlinkCore
import OSLog

/// 可选云端 Decisions API 共享错误类型（严禁包含任何 API Key 明文）。
public enum DecisionsAPIError: LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case missingAPIKey
    case unauthorized
    case rateLimited
    case httpError(statusCode: Int, message: String)
    case invalidResponse(String)
    case networkError(String)
    case preRedactionGateBlocked

    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(reason):
            return reason
        case .missingAPIKey:
            return "尚未配置云端决策 API Key，请在设置中填写"
        case .unauthorized:
            return "云端决策 API 鉴权失败（401/403），请检查 Keychain 中的 API Key"
        case .rateLimited:
            return "云端决策 API 触发频率限制（429），请稍后重试"
        case let .httpError(statusCode, message):
            return message.isEmpty ? "云端决策端点返回 HTTP \(statusCode)" : "云端决策端点返回 HTTP \(statusCode)：\(message)"
        case let .invalidResponse(detail):
            return "云端决策响应解析失败：\(detail)"
        case let .networkError(detail):
            return "云端决策网络请求失败：\(detail)"
        case .preRedactionGateBlocked:
            return "本机高敏预脱敏校验未通过，已阻断远程图像上传"
        }
    }
}

/// 选项值与说明（供 OpenAI `choices` 与 Gemini `criteria` 共享）。
public struct DecisionChoiceOption: Sendable, Codable, Equatable {
    public let value: String
    public let description: String

    public init(value: String, description: String) {
        self.value = value
        self.description = description
    }
}

/// 批量节点决策问题描述符（供 OpenAI `/v1/decisions` 与 Gemini `/v1beta/decisions` 共享构造与单测校验）。
public struct DecisionsQuestionItem: Sendable, Codable, Equatable {
    public let id: String
    public let type: String
    public let question: String
    public let options: [String]?

    public init(id: String, type: String, question: String, options: [String]? = nil) {
        self.id = id
        self.type = type
        self.question = question
        self.options = options
    }
}

/// OpenAI `/v1/decisions`（`gpt-6-luna`）云端决策适配器（纯 `URLSession`，零输出 Token 并行判别）。
/// 强制依赖 `LocalPreRedactionGate` 提供的预脱敏 SoM 图像与脱敏文本，绝不外泄高敏原文与未脱敏像素。
public final class OpenAIDecisionsEngine: SemanticDecisionEngine, Sendable {
    public let id: EngineID = .openAIDecisions
    public let requiresSoMImage: Bool = true

    /// OpenAI `/v1/decisions` 单次请求允许的最大问题数量上限。
    public static let maxQuestionsPerRequest = 400

    /// 供 OpenAI `choices` 与 Gemini `criteria` 共享的标准分类选项清单。
    public static let choiceOptionSpecs: [DecisionChoiceOption] = [
        DecisionChoiceOption(value: "keep", description: "非敏感或公共信息（如界面标签、公共品牌/软件名、孤立国家/省/城市、时间戳、默认关闭的内网 IP），保留原样不打码"),
        DecisionChoiceOption(value: "personName", description: "个人真实姓名、联系人、收件人或聊天发言人/网名昵称（含消息气泡上方名称、会话列表联系人、@提及与引用回复「昵称：消息」前缀，无论昵称是否像常规真名）"),
        DecisionChoiceOption(value: "financial", description: "银行卡号、银行账号、薪资、账户余额或敏感交易金额"),
        DecisionChoiceOption(value: "organization", description: "非公开公司、单位、组织机构或私有群聊/群组名称（含会话列表群名与顶部聊天标题）"),
        DecisionChoiceOption(value: "credential", description: "密码、API Key、访问令牌、私钥、验证码或其他安全凭证"),
        DecisionChoiceOption(value: "address", description: "包含街道门牌或房号的详细住址（不含孤立国家/省/城市）"),
        DecisionChoiceOption(value: "internalHost", description: "公网 IP 地址或不应公开的内部主机域名"),
        DecisionChoiceOption(value: "phone", description: "手机号或固定电话号码"),
        DecisionChoiceOption(value: "email", description: "电子邮箱地址"),
        DecisionChoiceOption(value: "idNumber", description: "身份证号、护照号、税号、车牌号等证件标识"),
        DecisionChoiceOption(value: "custom", description: "其他符合用户要求需要打码的敏感信息"),
    ]

    public static let choiceOptions: [String] = choiceOptionSpecs.map(\.value)

    private let configProvider: @Sendable () async -> DecisionsAPIConfig
    private let secretStore: any SecretStoring
    private let secretAccount: String
    private let session: URLSession

    public init(
        configProvider: @escaping @Sendable () async -> DecisionsAPIConfig = { .default },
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

    // MARK: - 连通性测试（直接探测真实 POST /v1/decisions 接口，不含截图像素）

    public static func testConnection(
        config: DecisionsAPIConfig,
        apiKey: String?,
        session: URLSession = .shared
    ) async throws -> String {
        let baseURL = try validatedBaseURL(from: config.baseURL)
        let modelName = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else {
            throw DecisionsAPIError.invalidConfiguration("尚未填写云端决策模型名称")
        }

        let timeout = TimeInterval(max(5, min(config.timeoutSeconds, 20)))
        let probeURL = decisionsEndpointURL(base: baseURL)
        var probeReq = URLRequest(url: probeURL)
        probeReq.httpMethod = "POST"
        probeReq.timeoutInterval = timeout
        probeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        probeReq.setValue("application/json", forHTTPHeaderField: "Accept")
        applyBearerAuth(to: &probeReq, apiKey: apiKey)

        let probePayload = OpenAIDecisionsRequestPayload(
            model: modelName,
            input: .string("Connectivity check from Blink."),
            questions: [
                OpenAIDecisionQuestionPayload(
                    name: "probe",
                    type: "predicate",
                    instructions: "Is this a connectivity check message?",
                    choices: nil
                ),
            ]
        )
        probeReq.httpBody = try JSONEncoder().encode(probePayload)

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
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }

        // 确认响应符合 Decisions 结构，防止代理静默返回非决策 JSON。
        let parsedItems = try parseRawDecisionItems(from: data)
        guard !parsedItems.isEmpty else {
            throw DecisionsAPIError.invalidResponse("端点返回 200 但未包含 answers/decisions 结果")
        }
        return "OpenAI Decisions 连接正常（模型：\(modelName)）"
    }

    // MARK: - 批量问题构造与校准置信度解析（公开静态方法便于单测直测）

    /// 基于新架构 `AIProjection` 构造带图关系语境的决策问题数组。
    ///
    /// 原始后备行优先进入问题列表：这些行正是结构投影没有覆盖的内容，不能被普通槽位数量挤掉。
    /// 不含受保护标签与 Tier A 已遮罩项。
    public static func buildQuestions(
        from projection: AIProjection,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [DecisionsQuestionItem] {
        var questions: [DecisionsQuestionItem] = []
        let limit = max(1, maxQuestions)

        for lineIndex in projection.rawFallbackLineIndices.sorted() {
            guard questions.count < limit else { break }
            let rawLineID = AIInputCompletenessValidator.rawLineID(for: lineIndex)
            questions.append(
                DecisionsQuestionItem(
                    id: "S\(rawLineID)",
                    type: "choice",
                    question: "根据打码要求，遗漏 OCR 行 [#\(rawLineID)]（未进入结构投影）应保留还是按哪一敏感类别打码？",
                    options: choiceOptions
                )
            )
        }

        for slotID in projection.slotsByID.keys.sorted() {
            guard questions.count < limit, let slot = projection.slotsByID[slotID] else { break }
            let contextDesc = projection.questionContextDescription(for: slot)
            if slot.isVisual {
                questions.append(
                    DecisionsQuestionItem(
                        id: "S\(slotID)",
                        type: "predicate",
                        question: "根据打码要求，编号 [#\(slotID)]（\(contextDesc)）是否需要打码？",
                        options: nil
                    )
                )
            } else {
                questions.append(
                    DecisionsQuestionItem(
                        id: "S\(slotID)",
                        type: "choice",
                        question: "根据打码要求，编号 [#\(slotID)]（\(contextDesc)）应保留还是按哪一敏感类别打码？",
                        options: choiceOptions
                    )
                )
            }
        }
        return questions
    }

    /// 将全部问题按协议上限切分为多个请求批次；请求上限不能造成未发送节点静默漏判。
    public static func batchedQuestions(
        from projection: AIProjection,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [[DecisionsQuestionItem]] {
        let all = buildQuestions(
            from: projection,
            maxQuestions: max(1, projection.slotsByID.count + projection.rawFallbackLineIndices.count)
        )
        let limit = max(1, maxQuestions)
        guard all.count > limit else { return all.isEmpty ? [] : [all] }
        return stride(from: 0, to: all.count, by: limit).map {
            Array(all[$0 ..< min($0 + limit, all.count)])
        }
    }

    public static func batchedQuestions(
        from sceneGraph: ScreenSceneGraph,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [[DecisionsQuestionItem]] {
        let all = buildQuestions(from: sceneGraph, maxQuestions: max(1, sceneGraph.candidatesByID.count + sceneGraph.tableColumnsByID.count))
        let limit = max(1, maxQuestions)
        guard all.count > limit else { return all.isEmpty ? [] : [all] }
        return stride(from: 0, to: all.count, by: limit).map {
            Array(all[$0 ..< min($0 + limit, all.count)])
        }
    }

    /// 解析基于 `AIProjection` 发起的 Decisions 响应（同时兼容数组 `answers` 与字典 `answers`）为 `ParsedDecisionEnvelope`。
    public static func parseProjectionDecisionsResponse(
        data: Data,
        projection: AIProjection,
        expectedIDs: [Int]? = nil
    ) throws -> ParsedDecisionEnvelope {
        let items = try parseRawDecisionItems(from: data)
        let reconciled = DecisionEnvelopeParser.reconcileProjectionAnswers(
            items,
            projection: projection,
            expectedIDs: expectedIDs
        )
        let envelope = ParsedDecisionEnvelope(
            slotHits: reconciled.hits,
            spanHits: [],
            columnHits: [],
            keepSlotIDs: reconciled.keep,
            parsedLayer: 1,
            parseStatus: reconciled.status
        )
        guard envelope.parseStatus.isUsable, expectedIDs != nil else { return envelope }
        return DecisionEnvelopeParser.reconcile(envelope, projection: projection)
    }

    /// 核对 Decisions API 是否覆盖了本次发送的全部问题。响应中的额外字段不能替代缺项。
    static func validateRawAnswerCoverage(
        _ items: [ParsedRawDecisionItem],
        expectedIDs: Set<String>
    ) -> DecisionParseStatus {
        var seen: Set<String> = []
        var duplicates: [String] = []
        for item in items {
            let id = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard expectedIDs.contains(id) else {
                return .invalid("决策 API 返回了未发送的问题 ID：\(id)")
            }
            if !seen.insert(id).inserted { duplicates.append(id) }
        }
        let missing = expectedIDs.subtracting(seen).sorted()
        if !missing.isEmpty || !duplicates.isEmpty {
            return .incomplete(
                expectedIDs: expectedIDs.sorted().compactMap(Int.init),
                missingIDs: missing.compactMap(Int.init),
                duplicateIDs: duplicates.sorted().compactMap(Int.init)
            )
        }
        return .complete
    }

    /// 为场景图中的所有待判候选节点与表格列构造批量 `questions` 数组。
    public static func buildQuestions(
        from sceneGraph: ScreenSceneGraph,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [DecisionsQuestionItem] {
        var questions: [DecisionsQuestionItem] = []
        let limit = max(1, maxQuestions)

        let orderedNodes = sceneGraph.candidatesByID.values.sorted { lhs, rhs in
            lhs.id.rawValue.localizedStandardCompare(rhs.id.rawValue) == .orderedAscending
        }

        for node in orderedNodes {
            guard questions.count < limit else { break }
            switch node.kind {
            case .faceAnchor, .barcodeAnchor, .graphicAnchor:
                let contextDesc = describeContext(node)
                questions.append(
                    DecisionsQuestionItem(
                        id: node.id.rawValue,
                        type: "predicate",
                        question: "视觉锚点 \(node.id.rawValue) (\(contextDesc)) 是否需要打码？",
                        options: nil
                    )
                )

            case .textSpan:
                let contextDesc = describeContext(node)
                questions.append(
                    DecisionsQuestionItem(
                        id: node.id.rawValue,
                        type: "choice",
                        question: "节点 \(node.id.rawValue) (\(contextDesc): \(node.surfaceText)) 应保留还是按哪一敏感类别打码？",
                        options: choiceOptions
                    )
                )

            case .tableColumn:
                continue
            }
        }

        let orderedColumns = sceneGraph.tableColumnsByID.values.sorted {
            $0.columnID.rawValue.localizedStandardCompare($1.columnID.rawValue) == .orderedAscending
        }
        for column in orderedColumns {
            guard questions.count < limit else { break }
            questions.append(
                DecisionsQuestionItem(
                    id: column.columnID.rawValue,
                    type: "choice",
                    question: "表格列 \(column.columnID.rawValue) (列名: \(column.headerTitle)) 的数据单元格应保留还是按哪一敏感类别打码？",
                    options: choiceOptions
                )
            )
        }

        return questions
    }

    /// 解析 OpenAI / Gemini Decisions 响应 JSON 为带校准置信度的 `[NodeDecision]`。
    public static func parseDecisionsResponse(
        data: Data,
        sceneGraph: ScreenSceneGraph,
        allowsExplicitKeepOverride: Bool
    ) throws -> [NodeDecision] {
        let items = try parseRawDecisionItems(from: data)
        var decisions: [NodeDecision] = []
        decisions.reserveCapacity(items.count)

        for item in items {
            let nodeID = CandidateNodeID(item.id.trimmingCharacters(in: .whitespacesAndNewlines))
            let node = sceneGraph.candidatesByID[nodeID]
            let isTableColumn = sceneGraph.tableColumnsByID[nodeID] != nil
            guard node != nil || isTableColumn else { continue }

            let outcome = interpretDecisionOutcome(item)
            switch outcome {
            case let .boolean(shouldRedact, confidence):
                let visualCategory = defaultVisualCategory(for: nodeID, node: node)
                if shouldRedact {
                    decisions.append(
                        NodeDecision(
                            nodeID: nodeID,
                            action: .redact,
                            category: visualCategory,
                            confidence: confidence,
                            shortLabel: nil
                        )
                    )
                } else {
                    let redactProb = 1.0 - confidence
                    // Tier B 预选允许基于整页语境纠偏；非预选项仍需用户显式保留指令。
                    let mayKeep = node?.defaultFastEnabled == true || allowsExplicitKeepOverride
                    if mayKeep, redactProb < 0.25 {
                        decisions.append(
                            NodeDecision(
                                nodeID: nodeID,
                                action: .keep,
                                category: visualCategory,
                                confidence: confidence,
                                shortLabel: nil
                            )
                        )
                    }
                }

            case let .keep(confidence):
                let redactProb = 1.0 - confidence
                let mayKeep = node?.defaultFastEnabled == true || allowsExplicitKeepOverride
                if mayKeep, redactProb < 0.25 {
                    let fallbackCat = defaultVisualCategory(for: nodeID, node: node)
                    decisions.append(
                        NodeDecision(
                            nodeID: nodeID,
                            action: .keep,
                            category: fallbackCat,
                            confidence: confidence,
                            shortLabel: nil
                        )
                    )
                }

            case let .redact(category, confidence):
                decisions.append(
                    NodeDecision(
                        nodeID: nodeID,
                        action: .redact,
                        category: category,
                        confidence: confidence,
                        shortLabel: nil
                    )
                )

            case .unknown:
                continue
            }
        }

        return decisions
    }

    // MARK: - 执行编排

    private func executeDecisions(
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        let projection = input.aiProjection
        let batches: [[DecisionsQuestionItem]]
        if let projection, projection.hasDecisionContent {
            batches = Self.batchedQuestions(from: projection, maxQuestions: Self.maxQuestionsPerRequest)
        } else {
            batches = Self.batchedQuestions(from: input.sceneGraph, maxQuestions: Self.maxQuestionsPerRequest)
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
            baseURL = try Self.validatedBaseURL(from: config.baseURL)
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

        let endpointURL = Self.decisionsEndpointURL(base: baseURL)
        for (batchIndex, questions) in batches.enumerated() {
            if Task.isCancelled { return }
            let expectedIDs = Set(questions.map(\.id))
            let requestQuestions: [OpenAIDecisionQuestionPayload] = questions.map { item in
                let isChoice = (item.type == "choice")
                return OpenAIDecisionQuestionPayload(
                    name: item.id,
                    type: isChoice ? "choice" : "predicate",
                    instructions: item.question,
                    choices: isChoice ? Self.choiceOptionSpecs : nil
                )
            }

            // 预脱敏 gate 失败时必须阻断整个远程调用；不能退化为只发文本继续请求。
            guard let somImage = input.somImageProvider?() else {
                BlinkLog.redaction.error("openai decisions request blocked: pre-redacted SoM image unavailable")
                continuation.yield(.degraded(.semanticError(message: DecisionsAPIError.preRedactionGateBlocked.localizedDescription)))
                return
            }

            var contentParts: [OpenAIDecisionContentPart] = [.text(promptText)]
            contentParts.append(.imageURL("data:image/jpeg;base64,\(somImage.jpegData.base64EncodedString())"))
            let payload = OpenAIDecisionsRequestPayload(
                model: config.modelName.trimmingCharacters(in: .whitespacesAndNewlines),
                input: .messages([OpenAIDecisionMessage(role: "user", content: contentParts)]),
                questions: requestQuestions
            )

            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.timeoutInterval = TimeInterval(max(5, config.timeoutSeconds))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            Self.applyBearerAuth(to: &request, apiKey: apiKey)

            do {
                request.httpBody = try JSONEncoder().encode(payload)
                let (data, response) = try await session.data(for: request)
                if Task.isCancelled { return }
                guard let http = response as? HTTPURLResponse else {
                    continuation.yield(.degraded(.semanticError(message: "云端决策端点返回非 HTTP 响应")))
                    return
                }
                guard (200 ... 299).contains(http.statusCode) else {
                    let err = Self.mapHTTPError(statusCode: http.statusCode, data: data)
                    BlinkLog.redaction.error("openai decisions api http error \(http.statusCode): \(err.localizedDescription)")
                    if err == .rateLimited {
                        continuation.yield(.degraded(.rateLimitedOrBusy))
                    } else {
                        continuation.yield(.degraded(.semanticError(message: err.localizedDescription)))
                    }
                    return
                }

                if Self.rawResponseHasTruncation(data) {
                    continuation.yield(.degraded(.semanticError(message: "云端决策响应被截断，已保留当前结果，请重试")))
                    return
                }
                if let projection, projection.hasDecisionContent {
                    let env = try Self.parseProjectionDecisionsResponse(
                        data: data,
                        projection: projection,
                        expectedIDs: questions.compactMap { Int($0.id.trimmingCharacters(in: CharacterSet(charactersIn: "Ss"))) }
                    )
                    if !env.parseStatus.isUsable {
                        continuation.yield(.degraded(.semanticError(message: "云端决策响应不完整或格式非法（批次 \(batchIndex + 1)/\(batches.count)）：\(Self.describeParseStatus(env.parseStatus))")))
                        return
                    }
                    if !env.isEmpty {
                        continuation.yield(.envelope(env))
                    }
                } else {
                    let rawItems = try Self.parseRawDecisionItems(from: data)
                    let coverage = Self.validateRawAnswerCoverage(rawItems, expectedIDs: expectedIDs)
                    guard coverage.isUsable else {
                        continuation.yield(.degraded(.semanticError(message: "云端决策响应未覆盖全部问题：\(Self.describeParseStatus(coverage))")))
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
                BlinkLog.redaction.warning("openai decisions api timed out")
                continuation.yield(.degraded(.timeout))
                return
            } catch {
                BlinkLog.redaction.error("openai decisions api failed: \(error.localizedDescription)")
                continuation.yield(.degraded(.semanticError(message: error.localizedDescription)))
                return
            }
        }
    }

    static func describeParseStatus(_ status: DecisionParseStatus) -> String {
        switch status {
        case .complete, .noFindings:
            return "完整"
        case let .invalid(message):
            return message
        case .truncated:
            return "模型输出被截断"
        case let .incomplete(expectedIDs, missingIDs, duplicateIDs):
            if !duplicateIDs.isEmpty {
                return "重复问题答案 \(duplicateIDs.sorted())"
            }
            if !missingIDs.isEmpty {
                return "缺少问题答案 \(missingIDs.sorted())（期望 \(expectedIDs.count) 项）"
            }
            return "答案与发送问题不一致"
        }
    }

    // MARK: - 通用 Decisions 响应解析（兼容 OpenAI 数组格式与 Gemini 字典格式）

    /// 解析任意 OpenAI 数组式或 Gemini 字典式 Decisions JSON 响应为规范化的条目列表。
    static func parseRawDecisionItems(from data: Data) throws -> [ParsedRawDecisionItem] {
        let rootObject: Any
        do {
            rootObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw DecisionsAPIError.invalidResponse(error.localizedDescription)
        }

        guard let rootDict = rootObject as? [String: Any] else {
            throw DecisionsAPIError.invalidResponse("response root is not a JSON object")
        }

        // 依次查找官方及常见兼容容器字段：`answers`、`decisions`、`results`。
        let containerValue: Any? = rootDict["answers"] ?? rootDict["decisions"] ?? rootDict["results"]
        guard let containerValue else {
            throw DecisionsAPIError.invalidResponse("missing answers/decisions field in response")
        }
        if containerValue is NSNull {
            throw DecisionsAPIError.invalidResponse("answers/decisions is null")
        }

        // 形态 A：OpenAI 官方数组格式 `answers: [{"name": "S1", "type": "choice", "choice": "personName", ...}]`
        if let array = containerValue as? [Any] {
            var items: [ParsedRawDecisionItem] = []
            items.reserveCapacity(array.count)
            for element in array {
                guard let itemDict = element as? [String: Any],
                      let parsed = parseSingleItemDictionary(itemDict, fallbackID: nil)
                else {
                    throw DecisionsAPIError.invalidResponse("answers 数组包含缺失 id 或答案字段的条目")
                }
                items.append(parsed)
            }
            return items
        }

        // 形态 B：Gemini 官方字典格式 `answers: {"S1": {"type": "choice", "choice": "personName", ...}}`
        if let map = containerValue as? [String: Any] {
            var items: [ParsedRawDecisionItem] = []
            items.reserveCapacity(map.count)
            for key in map.keys.sorted() {
                guard let itemDict = map[key] as? [String: Any],
                      let parsed = parseSingleItemDictionary(itemDict, fallbackID: key)
                else {
                    throw DecisionsAPIError.invalidResponse("answers 字典包含缺失答案字段的条目：\(key)")
                }
                items.append(parsed)
            }
            return items
        }

        throw DecisionsAPIError.invalidResponse("unsupported answers container shape")
    }

    private static func parseSingleItemDictionary(
        _ dict: [String: Any],
        fallbackID: String?
    ) -> ParsedRawDecisionItem? {
        let rawID = (dict["name"] as? String)
            ?? (dict["id"] as? String)
            ?? (dict["question_id"] as? String)
            ?? (dict["questionId"] as? String)
            ?? fallbackID
        guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }

        let typeStr = dict["type"] as? String
        var boolAnswer: Bool?
        var stringAnswer: String?

        // 依次提取 `choice`、`answer`、`value`、`result`（注意区分 JSON Bool 与 NSNumber 数值）。
        let candidateKeys = ["choice", "answer", "value", "result"]
        for key in candidateKeys {
            guard let rawVal = dict[key], !(rawVal is NSNull) else { continue }
            if let str = rawVal as? String {
                stringAnswer = str
                break
            }
            if let num = rawVal as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
                boolAnswer = num.boolValue
                break
            }
        }

        let confidence = extractFloat(dict["confidence"])
        let probability = extractFloat(dict["probability"])
        let noul = extractFloat(dict["noul"])
        let score = extractFloat(dict["score"])

        // 置信度/概率字段存在但类型非法或越界时，不能静默回退成 1.0。
        let numericKeys = ["confidence", "probability", "noul", "score"]
        for key in numericKeys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            guard let value = extractFloat(raw), value.isFinite, (0.0 ... 1.0).contains(value) else {
                return nil
            }
        }

        // 若没有直接给出 `choice`/`answer`，但提供了 `probabilities` 字典（如 {"keep": 0.05, "personName": 0.95}），取最高概率项。
        var inferredChoiceProb: Float?
        if stringAnswer == nil, boolAnswer == nil,
           let probMap = (dict["probabilities"] as? [String: Any]) ?? (dict["scores"] as? [String: Any])
        {
            var bestKey: String?
            var bestVal: Float = -1
            for (k, v) in probMap {
                if let f = extractFloat(v), f > bestVal {
                    bestVal = f
                    bestKey = k
                }
            }
            if let bestKey, bestVal >= 0 {
                stringAnswer = bestKey
                inferredChoiceProb = bestVal
            }
        }

        guard boolAnswer != nil
            || (stringAnswer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            || probability != nil
            || noul != nil
            || score != nil
        else {
            return nil
        }

        return ParsedRawDecisionItem(
            id: id,
            type: typeStr,
            boolAnswer: boolAnswer,
            stringAnswer: stringAnswer,
            confidence: confidence ?? inferredChoiceProb,
            probability: probability,
            noul: noul,
            score: score
        )
    }

    private static func extractFloat(_ value: Any?) -> Float? {
        guard let value, !(value is NSNull) else { return nil }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.floatValue
        }
        if let str = value as? String, let f = Float(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return f
        }
        return nil
    }

    // MARK: - 内部辅助

    private func evaluateAvailability(for config: DecisionsAPIConfig) -> DetailedEngineAvailability {
        guard config.isConfigured else {
            return .unavailable(.aiUnavailable(message: "尚未配置云端决策 API 地址或模型名称，请在设置中填写"))
        }
        let isLocalhost = Self.isLocalhostURL(config.baseURL)
        if !isLocalhost {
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

    static func validatedBaseURL(from raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            throw DecisionsAPIError.invalidConfiguration("无效的云端决策 API 地址：\(trimmed)")
        }
        return url
    }

    static func decisionsEndpointURL(base: URL) -> URL {
        var raw = base.absoluteString
        while raw.hasSuffix("/") { raw.removeLast() }
        if raw.hasSuffix("/decisions") {
            return URL(string: raw) ?? base
        }
        return OpenAICompatibleEngine.endpointURL(base: base, pathComponent: "decisions")
    }

    static func isLocalhostURL(_ raw: String) -> Bool {
        guard let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    private static func applyBearerAuth(to request: inout URLRequest, apiKey: String?) {
        guard let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return
        }
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
    }

    static func describeContext(_ node: RedactionCandidateNode) -> String {
        switch node.structuralContext {
        case let .plain(tier):
            return "\(node.regionRole.rawValue)/\(tier.rawValue)"
        case let .chat(role, isSenderName, _):
            let side = switch role {
            case .incomingLeft: "左侧对方气泡"
            case .outgoingRight: "右侧本人气泡"
            case .systemCenter: "居中系统消息"
            }
            return isSenderName ? "\(side)昵称" : side
        case let .keyValue(keyLabel):
            return "表单字段:\(keyLabel)"
        case let .tableCell(tableID, colIdx, header, rowIdx):
            return "表格\(tableID)第\(rowIdx)行第\(colIdx)列(\(header))"
        case .terminalOrCode:
            return "终端或代码"
        case let .visual(roleDescription, nearbyText):
            if let nearbyText, !nearbyText.isEmpty {
                return "\(roleDescription)，邻近文字：\(nearbyText)"
            }
            return roleDescription
        }
    }

    static func defaultVisualCategory(
        for nodeID: CandidateNodeID,
        node: RedactionCandidateNode?
    ) -> SensitiveCategory {
        if let node {
            switch node.kind {
            case .faceAnchor, .graphicAnchor: return .face
            case .barcodeAnchor: return .barcode
            case .textSpan, .tableColumn: return .custom
            }
        }
        if nodeID.rawValue.hasPrefix("B") { return .barcode }
        if nodeID.rawValue.hasPrefix("F") || nodeID.rawValue.hasPrefix("G") { return .face }
        return .custom
    }

    static func mapHTTPError(statusCode: Int, data: Data) -> DecisionsAPIError {
        if statusCode == 401 || statusCode == 403 {
            return .unauthorized
        }
        if statusCode == 429 {
            return .rateLimited
        }
        struct ErrorEnvelope: Decodable {
            struct Detail: Decodable { let message: String? }
            let error: Detail?
            let message: String?
        }
        let message: String
        if let decoded = try? JSONDecoder().decode(ErrorEnvelope.self, from: data) {
            message = decoded.error?.message ?? decoded.message ?? ""
        } else if let raw = String(data: data, encoding: .utf8) {
            message = String(raw.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            message = ""
        }
        return .httpError(statusCode: statusCode, message: message)
    }

    enum InterpretedDecisionOutcome {
        case boolean(shouldRedact: Bool, confidence: Float)
        case keep(confidence: Float)
        case redact(category: SensitiveCategory, confidence: Float)
        case unknown
    }

    static func interpretDecisionOutcome(_ item: ParsedRawDecisionItem) -> InterpretedDecisionOutcome {
        let clampedConfidence = min(max(item.resolvedConfidence, 0.0), 1.0)
        let normalizedType = item.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. 显式布尔答案（如 `answer: true/false`）
        if let boolVal = item.boolAnswer {
            return .boolean(shouldRedact: boolVal, confidence: clampedConfidence)
        }

        // 2. 显式字符串答案（`choice` / `answer` / `value` / `result`）
        if let rawStr = item.stringAnswer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawStr.isEmpty {
            let lower = rawStr.lowercased()
            if lower == "yes" || lower == "true" {
                let conf = min(max(item.probability ?? item.noul ?? item.confidence ?? 1.0, 0.0), 1.0)
                return .boolean(shouldRedact: true, confidence: conf)
            }
            if lower == "no" || lower == "false" {
                // 当答复为 no/false 时，`confidence` 表示答复为否的置信度；若只有 P(yes) 的 probability，则 P(no) = 1 - probability。
                let noConf: Float
                if let explicitConf = item.confidence {
                    noConf = explicitConf
                } else if let probYes = item.probability ?? item.noul {
                    // probability/noul 表示 P(yes)；no 的概率必须取其补数。
                    noConf = 1.0 - probYes
                } else {
                    noConf = 1.0
                }
                return .boolean(shouldRedact: false, confidence: min(max(noConf, 0.0), 1.0))
            }
            if lower == "keep" || lower == "safe" || lower == "none" || lower == "skip" {
                return .keep(confidence: clampedConfidence)
            }
            if let category = DecisionEnvelopeParser.mapCategory(lower) {
                return .redact(category: category, confidence: clampedConfidence)
            }
        }

        // 3. 官方 `predicate` / `noul` 纯概率响应（仅返回 `probability: 0.94` 或 `noul: 0.94`，无 `answer` 字段）
        if normalizedType == "predicate" || normalizedType == "noul" || item.noul != nil || item.probability != nil {
            if let probTrue = item.noul ?? item.probability {
                let p = min(max(probTrue, 0.0), 1.0)
                if p >= 0.5 {
                    return .boolean(shouldRedact: true, confidence: p)
                } else {
                    return .boolean(shouldRedact: false, confidence: 1.0 - p)
                }
            }
        }

        return .unknown
    }

    static func rawResponseHasTruncation(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        for key in ["finish_reason", "stop_reason", "truncated"] {
            if let reason = root[key] as? String,
               ["length", "max_tokens", "max_output_tokens"].contains(reason.lowercased())
            {
                return true
            }
            if let truncated = root[key] as? Bool, truncated { return true }
        }
        return false
    }
}

// MARK: - OpenAI POST /v1/decisions 官方请求 DTO 与共享解析中间结构

private struct OpenAIDecisionsRequestPayload: Encodable {
    let model: String
    let input: OpenAIDecisionsInput
    let questions: [OpenAIDecisionQuestionPayload]
}

private enum OpenAIDecisionsInput: Encodable {
    case string(String)
    case messages([OpenAIDecisionMessage])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(text):
            try container.encode(text)
        case let .messages(messages):
            try container.encode(messages)
        }
    }
}

private struct OpenAIDecisionMessage: Encodable {
    let role: String
    let content: [OpenAIDecisionContentPart]
}

private enum OpenAIDecisionContentPart: Encodable {
    case text(String)
    case imageURL(String)

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case imageURL = "image_url"
    }

    private struct ImageURLObject: Encodable {
        let url: String
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .text(text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case let .imageURL(url):
            try container.encode("image_url", forKey: .type)
            try container.encode(ImageURLObject(url: url), forKey: .imageURL)
        }
    }
}

private struct OpenAIDecisionQuestionPayload: Encodable {
    let name: String
    let type: String
    let instructions: String
    let choices: [DecisionChoiceOption]?
}

struct ParsedRawDecisionItem: Sendable {
    let id: String
    let type: String?
    let boolAnswer: Bool?
    let stringAnswer: String?
    let confidence: Float?
    let probability: Float?
    let noul: Float?
    let score: Float?

    var resolvedConfidence: Float {
        confidence ?? probability ?? noul ?? score ?? 1.0
    }
}
