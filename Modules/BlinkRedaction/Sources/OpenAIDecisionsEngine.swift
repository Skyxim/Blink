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

/// 批量节点决策问题描述符（供 OpenAI `/v1/decisions` 与 Gemini `gemini-decision-1` 共享构造与单测校验）。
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

/// OpenAI `/v1/decisions` 可选云端策略适配器（纯 `URLSession`，零输出 Token 并行判别）。
/// 强制依赖 `LocalPreRedactionGate` 提供的预脱敏 SoM 图像与 `⟦Rn⟧` 脱敏文本，绝不外泄高敏原文与未脱敏像素。
public final class OpenAIDecisionsEngine: SemanticDecisionEngine, Sendable {
    public let id: EngineID = .openAIDecisions
    public let requiresSoMImage: Bool = true

    /// OpenAI `/v1/decisions` 单次请求允许的最大问题数量上限。
    public static let maxQuestionsPerRequest = 400

    public static let choiceOptions: [String] = [
        "keep",
        "personName",
        "financial",
        "organization",
        "credential",
        "address",
        "internalHost",
        "phone",
        "email",
        "idNumber",
        "custom",
    ]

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

    // MARK: - 连通性测试（供设置页一键校验）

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
        let modelsURL = OpenAICompatibleEngine.endpointURL(base: baseURL, pathComponent: "models")
        var request = URLRequest(url: modelsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        applyBearerAuth(to: &request, apiKey: apiKey)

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
            return "OpenAI Decisions 连接正常（模型：\(modelName)）"
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw DecisionsAPIError.unauthorized
        }

        // 部分代理不提供 `/models`，回退执行最小 `/decisions` 探测（不含截图像素）。
        if [404, 405, 501].contains(http.statusCode) {
            let probeURL = OpenAICompatibleEngine.endpointURL(base: baseURL, pathComponent: "decisions")
            var probeReq = URLRequest(url: probeURL)
            probeReq.httpMethod = "POST"
            probeReq.timeoutInterval = timeout
            probeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            probeReq.setValue("application/json", forHTTPHeaderField: "Accept")
            applyBearerAuth(to: &probeReq, apiKey: apiKey)

            let probePayload = OpenAIDecisionsRequestPayload(
                model: modelName,
                input: [
                    .text("connectivity check"),
                ],
                questions: [
                    DecisionsQuestionItem(id: "N0", type: "predicate", question: "Is this a test?"),
                ]
            )
            probeReq.httpBody = try JSONEncoder().encode(probePayload)
            let (probeData, probeResp) = try await session.data(for: probeReq)
            guard let probeHTTP = probeResp as? HTTPURLResponse else {
                throw DecisionsAPIError.invalidResponse("non-http response")
            }
            guard (200 ... 299).contains(probeHTTP.statusCode) else {
                throw mapHTTPError(statusCode: probeHTTP.statusCode, data: probeData)
            }
            return "OpenAI Decisions 探测成功（模型：\(modelName)）"
        }

        throw mapHTTPError(statusCode: http.statusCode, data: data)
    }

    // MARK: - 批量问题构造与校准置信度解析（公开静态方法便于单测直测）

    /// 基于新架构 `AIProjection` 为每个可打码槽位构造带图关系语境的决策问题数组（不含受保护标签与 Tier A 已遮罩项）。
    public static func buildQuestions(
        from projection: AIProjection,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [DecisionsQuestionItem] {
        var questions: [DecisionsQuestionItem] = []
        let limit = max(1, maxQuestions)

        for slotID in projection.slotsByID.keys.sorted() {
            guard questions.count < limit, let slot = projection.slotsByID[slotID] else { break }
            let contextDesc = projection.questionContextDescription(for: slot)
            if slot.isVisual {
                questions.append(
                    DecisionsQuestionItem(
                        id: "S\(slotID)",
                        type: "predicate",
                        question: "编号 [#\(slotID)]（\(contextDesc)）是否需要打码？",
                        options: nil
                    )
                )
            } else {
                questions.append(
                    DecisionsQuestionItem(
                        id: "S\(slotID)",
                        type: "choice",
                        question: "编号 [#\(slotID)]（\(contextDesc)）应保留还是按哪一敏感类别打码？",
                        options: choiceOptions
                    )
                )
            }
        }
        return questions
    }

    /// 解析基于 `AIProjection` 发起的 Decisions 响应为 `ParsedDecisionEnvelope`。
    public static func parseProjectionDecisionsResponse(
        data: Data,
        projection: AIProjection
    ) throws -> ParsedDecisionEnvelope {
        let envelope: DecisionsResponseEnvelope
        do {
            envelope = try JSONDecoder().decode(DecisionsResponseEnvelope.self, from: data)
        } catch {
            throw DecisionsAPIError.invalidResponse(error.localizedDescription)
        }

        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        var keepSlotIDs: [Int] = []

        for item in envelope.resolvedItems {
            let trimmedID = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let numericStr = trimmedID.hasPrefix("S") || trimmedID.hasPrefix("s")
                ? String(trimmedID.dropFirst())
                : trimmedID
            guard let slotID = Int(numericStr), let slot = projection.slotsByID[slotID] else { continue }
            let confidence = min(max(item.resolvedConfidence, 0.0), 1.0)

            if let boolAnswer = item.answer.boolValue {
                if boolAnswer {
                    let cat: SensitiveCategory = (slot.visualKind == .barcode) ? .barcode : .face
                    slotHits.append(.init(slotID: slotID, category: cat, confidence: confidence))
                } else if (1.0 - confidence) < 0.25 {
                    keepSlotIDs.append(slotID)
                }
                continue
            }

            if let strAnswer = item.answer.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !strAnswer.isEmpty {
                let lower = strAnswer.lowercased()
                if lower == "keep" || lower == "safe" || lower == "false" || lower == "no" {
                    if (1.0 - confidence) < 0.25 {
                        keepSlotIDs.append(slotID)
                    }
                } else if let category = DecisionEnvelopeParser.mapCategory(lower) {
                    slotHits.append(.init(slotID: slotID, category: category, confidence: confidence))
                }
            }
        }

        return ParsedDecisionEnvelope(
            slotHits: slotHits,
            spanHits: [],
            columnHits: [],
            keepSlotIDs: Array(Set(keepSlotIDs)).sorted(),
            parsedLayer: 1
        )
    }

    /// 为场景图中的所有待判候选节点与表格列构造批量 `questions` 数组。
    public static func buildQuestions(
        from sceneGraph: ScreenSceneGraph,
        maxQuestions: Int = maxQuestionsPerRequest
    ) -> [DecisionsQuestionItem] {
        var questions: [DecisionsQuestionItem] = []
        let limit = max(1, maxQuestions)

        // 按稳定编号顺序遍历候选节点（N*、F*、B*、G*）。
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

        // 附加表格列级快捷问题（供按列整体决策）。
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

    /// 解析 OpenAI `/v1/decisions` 响应 JSON 为带校准置信度的 `[NodeDecision]`。
    public static func parseDecisionsResponse(
        data: Data,
        sceneGraph: ScreenSceneGraph,
        allowsExplicitKeepOverride: Bool
    ) throws -> [NodeDecision] {
        let envelope: DecisionsResponseEnvelope
        do {
            envelope = try JSONDecoder().decode(DecisionsResponseEnvelope.self, from: data)
        } catch {
            throw DecisionsAPIError.invalidResponse(error.localizedDescription)
        }

        let items = envelope.resolvedItems
        var decisions: [NodeDecision] = []
        decisions.reserveCapacity(items.count)

        for item in items {
            let nodeID = CandidateNodeID(item.id.trimmingCharacters(in: .whitespacesAndNewlines))
            let node = sceneGraph.candidatesByID[nodeID]
            let isTableColumn = sceneGraph.tableColumnsByID[nodeID] != nil
            guard node != nil || isTableColumn else { continue }

            let confidence = min(max(item.resolvedConfidence, 0.0), 1.0)

            // 1. Predicate 布尔判别（视觉锚点 F* / B* / G*）。
            if let boolAnswer = item.answer.boolValue {
                let visualCategory = defaultVisualCategory(for: nodeID, node: node)
                if boolAnswer {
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
                    // `answer == false` 时，`redactProb = 1 - confidence`；仅在显式保留指令且低于 0.25 时输出 `.keep`。
                    let redactProb = 1.0 - confidence
                    if allowsExplicitKeepOverride, node?.defaultFastEnabled == true, redactProb < 0.25 {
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
                continue
            }

            // 2. Choice 多分类判别（文本节点 N* 与表格列 @T1.Cc）。
            if let strAnswer = item.answer.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !strAnswer.isEmpty {
                let lower = strAnswer.lowercased()
                if lower == "keep" || lower == "safe" || lower == "false" || lower == "no" {
                    let redactProb = 1.0 - confidence
                    if allowsExplicitKeepOverride, node?.defaultFastEnabled == true, redactProb < 0.25 {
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
                    continue
                }

                let category = CompactDecisionParser.mapCategoryCode(lower, for: nodeID)
                decisions.append(
                    NodeDecision(
                        nodeID: nodeID,
                        action: .redact,
                        category: category,
                        confidence: confidence,
                        shortLabel: nil
                    )
                )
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
        let questions: [DecisionsQuestionItem]
        if let projection, !projection.slotsByID.isEmpty {
            questions = Self.buildQuestions(from: projection, maxQuestions: Self.maxQuestionsPerRequest)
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
            baseURL = try Self.validatedBaseURL(from: config.baseURL)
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

        var inputParts: [OpenAIDecisionsInputPart] = []
        if let somImage = input.somImageProvider?() {
            let base64 = somImage.jpegData.base64EncodedString()
            inputParts.append(.image(dataURL: "data:image/jpeg;base64,\(base64)"))
        }
        inputParts.append(.text(promptText))

        let payload = OpenAIDecisionsRequestPayload(
            model: config.modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            input: inputParts,
            questions: questions
        )

        let endpointURL = Self.decisionsEndpointURL(base: baseURL)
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
                if err == .rateLimited {
                    continuation.yield(.degraded(.rateLimitedOrBusy))
                } else {
                    continuation.yield(.degraded(.semanticError(message: err.localizedDescription)))
                }
                return
            }

            if let projection, !projection.slotsByID.isEmpty {
                let env = try Self.parseProjectionDecisionsResponse(data: data, projection: projection)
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
            BlinkLog.redaction.warning("openai decisions api timed out")
            continuation.yield(.degraded(.timeout))
        } catch {
            BlinkLog.redaction.error("openai decisions api failed: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: error.localizedDescription)))
        }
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
}

// MARK: - 请求与响应内部 DTO（OpenAI & Gemini 共享响应解析骨架）

private struct OpenAIDecisionsRequestPayload: Encodable {
    let model: String
    let input: [OpenAIDecisionsInputPart]
    let questions: [DecisionsQuestionItem]
}

private enum OpenAIDecisionsInputPart: Encodable {
    case image(dataURL: String)
    case text(String)

    private enum CodingKeys: String, CodingKey {
        case type
        case imageURL = "image_url"
        case text
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .image(dataURL):
            try container.encode("input_image", forKey: .type)
            try container.encode(dataURL, forKey: .imageURL)
        case let .text(text):
            try container.encode("input_text", forKey: .type)
            try container.encode(text, forKey: .text)
        }
    }
}

struct DecisionsResponseEnvelope: Decodable {
    let decisions: [DecisionResponseItem]?
    let results: [DecisionResponseItem]?
    let answers: [DecisionResponseItem]?

    var resolvedItems: [DecisionResponseItem] {
        decisions ?? results ?? answers ?? []
    }
}

struct DecisionResponseItem: Decodable {
    let id: String
    let answer: DecisionAnswerValue
    let confidence: Float?
    let probability: Float?
    let score: Float?

    var resolvedConfidence: Float {
        confidence ?? probability ?? score ?? 1.0
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case questionId = "question_id"
        case answer
        case choice
        case value
        case result
        case confidence
        case probability
        case score
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let rawID = try? container.decode(String.self, forKey: .id) {
            id = rawID
        } else {
            id = try container.decode(String.self, forKey: .questionId)
        }

        if let val = try? container.decode(DecisionAnswerValue.self, forKey: .answer) {
            answer = val
        } else if let val = try? container.decode(DecisionAnswerValue.self, forKey: .choice) {
            answer = val
        } else if let val = try? container.decode(DecisionAnswerValue.self, forKey: .value) {
            answer = val
        } else if let val = try? container.decode(DecisionAnswerValue.self, forKey: .result) {
            answer = val
        } else {
            answer = .none
        }

        confidence = try? container.decodeIfPresent(Float.self, forKey: .confidence)
        probability = try? container.decodeIfPresent(Float.self, forKey: .probability)
        score = try? container.decodeIfPresent(Float.self, forKey: .score)
    }
}

enum DecisionAnswerValue: Decodable {
    case bool(Bool)
    case string(String)
    case none

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else {
            self = .none
        }
    }
}
