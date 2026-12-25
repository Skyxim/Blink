import Foundation
import FoundationModels
import BlinkCore
import OSLog

// MARK: - 语义引擎扩展事件与 Prompt 组装

/// 语义引擎细粒度流式事件（向主管线暴露护栏跳过行与结构化降级原因，同时兼容基础 `SemanticRedactionEngine`）。
public enum SemanticEngineEvent: Sendable, Equatable {
    case findings([SemanticFinding])
    case skippedLines(indices: [Int], reason: String)
    case degraded(DegradeReason)
}

/// 可上报结构化降级与跳过行信息的语义引擎协议。
public protocol ReportingSemanticRedactionEngine: SemanticRedactionEngine {
    func detailedAvailability() async -> DetailedEngineAvailability
    func analyzeWithEvents(_ input: SemanticInput) -> AsyncThrowingStream<SemanticEngineEvent, Error>
}

/// 结构化引擎可用性结果，便于主管线准确映射到 `DegradeReason`。
public enum DetailedEngineAvailability: Sendable, Equatable {
    case available
    case unavailable(DegradeReason)

    public var engineAvailability: EngineAvailability {
        switch self {
        case .available:
            .available
        case let .unavailable(reason):
            .unavailable(reason: reason.localizedMessage)
        }
    }
}

/// 语义打码 Prompt 组装器：将固定安全与逐字输出约束锁定在 `instructions`，
/// 用户预设与临时指令仅拼接至任务正文，防止覆盖输出格式约束。
public enum SemanticPromptBuilder {
    /// 组装最终的 `ResolvedPrompt`。
    public static func build(
        preset: PromptPreset?,
        customDirective: String?
    ) -> ResolvedPrompt {
        let effectivePreset = preset ?? BuiltInPromptPresets.general
        let categoryList = effectivePreset.categories.map(\.rawValue).joined(separator: ", ")

        let instructions = """
        截图隐私审查：从带行号文本中找出需打码的敏感原文。
        规则：
        1. lineIndex 填方括号行号整数；exactText 逐字复制该行原文子串，严禁改写补全。
        2. 忽略 ⟦Rn⟧ 占位符、普通界面词和代码关键字。
        3. reason 极简（≤8字，如“人名”“密钥”“自定义”）；无敏感项返回 findings: []。
        关注类别：\(categoryList)。
        """

        let trimmedDirective = customDirective?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedDirective = (trimmedDirective?.isEmpty == false) ? trimmedDirective : nil

        return ResolvedPrompt(
            instructions: instructions,
            presetBody: effectivePreset.body,
            customDirective: sanitizedDirective
        )
    }

    /// 组装单个文本块的模型输入 Prompt。
    public static func formatChunkPrompt(
        prompt: ResolvedPrompt,
        lines: [NumberedLine]
    ) -> String {
        var sections: [String] = []
        sections.append("重点：\(prompt.presetBody)")
        if let directive = prompt.customDirective, !directive.isEmpty {
            sections.append("额外要求：\(directive)")
        }
        let numberedBody = lines.map { "[\($0.index)] \($0.text)" }.joined(separator: "\n")
        sections.append("文本：\n\(numberedBody)")
        return sections.joined(separator: "\n")
    }
}

// MARK: - Foundation Models @Generable 结构化输出模型

@Generable
enum SemanticCategoryDTO: String, CaseIterable, Sendable {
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

    var sensitiveCategory: SensitiveCategory {
        switch self {
        case .personName: .personName
        case .address: .address
        case .phone: .phone
        case .email: .email
        case .idNumber: .idNumber
        case .financial: .financial
        case .credential: .credential
        case .internalHost: .internalHost
        case .organization: .organization
        case .custom: .custom
        }
    }
}

@Generable
struct SemanticFindingDTO: Sendable {
    @Guide(description: "行号整数")
    var lineIndex: Int

    @Guide(description: "逐字复制的敏感原文子串")
    var exactText: String

    var category: SemanticCategoryDTO

    @Guide(description: "极简理由，≤8字，如人名/密钥/自定义")
    var reason: String
}

@Generable
struct RedactionAnalysis: Sendable {
    @Guide(description: "需打码片段，无则为空数组", .maximumCount(48))
    var findings: [SemanticFindingDTO]
}

/// 面向亚秒级候选节点决策的极简 `@Generable` 输出契约（仅输出节点编码，不抄写原文）。
@Generable
struct CompactNodeDecisionsDTO: Sendable {
    @Guide(description: "命中项编码列表，格式如 N1:p、F1:v、@T1.C3:f，保留豁免写 -F2；无命中返回空数组", .maximumCount(64))
    var hits: [String]
}

/// 新架构 `@Generable` 局部片段裁决项。
@Generable
struct GroupedSpanDecisionDTO: Sendable {
    @Guide(description: "槽位整数编号")
    var id: Int

    @Guide(description: "该槽位原文中的敏感子串")
    var text: String

    var category: SemanticCategoryDTO
}

/// 新架构按类别分组的 `@Generable` 强类型输出契约（免记字母码、由系统解码器强约束）。
@Generable
struct GroupedNodeDecisionsDTO: Sendable {
    @Guide(description: "人名槽位编号列表", .maximumCount(32))
    var personName: [Int]

    @Guide(description: "电话槽位编号列表", .maximumCount(16))
    var phone: [Int]

    @Guide(description: "邮箱槽位编号列表", .maximumCount(16))
    var email: [Int]

    @Guide(description: "含街道门牌的详细住址槽位编号列表（不含国家/州/城市）", .maximumCount(16))
    var address: [Int]

    @Guide(description: "证件号槽位编号列表", .maximumCount(16))
    var idNumber: [Int]

    @Guide(description: "金额/薪资/银行卡/账号槽位编号列表", .maximumCount(32))
    var financial: [Int]

    @Guide(description: "密钥/密码/令牌槽位编号列表", .maximumCount(16))
    var credential: [Int]

    @Guide(description: "内网主机或IP槽位编号列表", .maximumCount(16))
    var internalHost: [Int]

    @Guide(description: "非公开组织/群名槽位编号列表（不含知名公共品牌）", .maximumCount(16))
    var organization: [Int]

    @Guide(description: "头像/人脸/二维码槽位编号列表", .maximumCount(16))
    var faceOrQR: [Int]

    @Guide(description: "其他按要求打码的槽位编号列表", .maximumCount(16))
    var other: [Int]

    @Guide(description: "仅需打码长正文其中局部时的片段列表", .maximumCount(16))
    var spans: [GroupedSpanDecisionDTO]

    @Guide(description: "需取消预选误报或按指令保留的槽位编号列表", .maximumCount(16))
    var keep: [Int]

    func toParsedEnvelope() -> ParsedDecisionEnvelope {
        var slotHits: [ParsedDecisionEnvelope.SlotHit] = []
        for id in personName { slotHits.append(.init(slotID: id, category: .personName)) }
        for id in phone { slotHits.append(.init(slotID: id, category: .phone)) }
        for id in email { slotHits.append(.init(slotID: id, category: .email)) }
        for id in address { slotHits.append(.init(slotID: id, category: .address)) }
        for id in idNumber { slotHits.append(.init(slotID: id, category: .idNumber)) }
        for id in financial { slotHits.append(.init(slotID: id, category: .financial)) }
        for id in credential { slotHits.append(.init(slotID: id, category: .credential)) }
        for id in internalHost { slotHits.append(.init(slotID: id, category: .internalHost)) }
        for id in organization { slotHits.append(.init(slotID: id, category: .organization)) }
        for id in faceOrQR { slotHits.append(.init(slotID: id, category: .face)) }
        for id in other { slotHits.append(.init(slotID: id, category: .custom)) }

        let spanHits = spans.map {
            ParsedSpanDecision(slotID: $0.id, text: $0.text, category: $0.category.sensitiveCategory)
        }
        return ParsedDecisionEnvelope(
            slotHits: slotHits,
            spanHits: spanHits,
            columnHits: [],
            keepSlotIDs: Array(Set(keep)).sorted(),
            parsedLayer: 1
        )
    }
}

// MARK: - 分块工具（纯函数可单测）

/// 将带行号文本按 token 预算切块（块间重叠 1 行），并对超长单行按字符窗口拆分。
public enum SemanticChunker {
    /// 启发式 token 估算（兼顾中英混排，UTF-8 字节数 / 2.2 向上取整）。
    public static func estimateTokenCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return max(1, Int(ceil(Double(text.utf8.count) / 2.2)))
    }

    /// 按最大 token 预算将输入行拆分为若干块，块间重叠 `overlapLines` 行。
    public static func makeChunks(
        lines: [NumberedLine],
        maxTokensPerChunk: Int,
        overlapLines: Int = 1,
        tokenCounter: (String) -> Int = estimateTokenCount
    ) -> [[NumberedLine]] {
        guard !lines.isEmpty else { return [] }
        let safeBudget = max(64, maxTokensPerChunk)

        // 第一步：对超长单行先按字符窗口拆分为多段，保留原 `lineIndex`。
        var expandedLines: [NumberedLine] = []
        expandedLines.reserveCapacity(lines.count)
        for line in lines {
            let formatted = "[\(line.index)] \(line.text)"
            if tokenCounter(formatted) <= safeBudget {
                expandedLines.append(line)
            } else {
                expandedLines.append(contentsOf: splitOversizedLine(line, maxTokens: safeBudget, tokenCounter: tokenCounter))
            }
        }

        // 第二步：按预算顺序打包，并在相邻块之间保留 1 行重叠。
        var chunks: [[NumberedLine]] = []
        var cursor = 0
        while cursor < expandedLines.count {
            var currentChunk: [NumberedLine] = []
            var currentTokens = 0
            var idx = cursor

            while idx < expandedLines.count {
                let candidate = expandedLines[idx]
                let lineTokens = tokenCounter("[\(candidate.index)] \(candidate.text)\n")
                if !currentChunk.isEmpty, currentTokens + lineTokens > safeBudget {
                    break
                }
                currentChunk.append(candidate)
                currentTokens += lineTokens
                idx += 1
            }

            chunks.append(currentChunk)
            if idx >= expandedLines.count {
                break
            }

            let step = max(1, currentChunk.count - overlapLines)
            cursor += step
        }

        return chunks
    }

    /// 将超长单行按字符窗口拆分（窗口间保留少量字符重叠避免切断词尾），保持原行号不变。
    static func splitOversizedLine(
        _ line: NumberedLine,
        maxTokens: Int,
        tokenCounter: (String) -> Int = estimateTokenCount
    ) -> [NumberedLine] {
        let chars = Array(line.text)
        guard !chars.isEmpty else { return [line] }

        // 根据每个字符的平均估算 token 粗算窗口长度，并确保每窗口至少 24 个字符。
        let prefixOverhead = tokenCounter("[\(line.index)] ") + 8
        let usableTokens = max(32, maxTokens - prefixOverhead)
        let fullTokens = max(1, tokenCounter(line.text))
        let avgCharsPerToken = max(0.5, Double(chars.count) / Double(fullTokens))
        let windowSize = max(24, Int(floor(Double(usableTokens) * avgCharsPerToken * 0.85)))
        let overlapChars = min(16, windowSize / 6)
        let step = max(1, windowSize - overlapChars)

        var segments: [NumberedLine] = []
        var start = 0
        while start < chars.count {
            let end = min(chars.count, start + windowSize)
            let slice = String(chars[start ..< end])
            segments.append(NumberedLine(index: line.index, text: slice))
            if end >= chars.count {
                break
            }
            start += step
        }
        return segments
    }
}

// MARK: - Apple Foundation Models 语义打码引擎

/// 基于 macOS 26+ Apple Foundation Models (`@Generable`) 的本地语义打码与节点决策引擎。
public final class FoundationModelsEngine: ReportingSemanticRedactionEngine, SemanticDecisionEngine, Sendable {
    public let id: EngineID = .foundationModels
    public let requiresSoMImage: Bool = false

    /// 单块软超时（默认 8 秒）。
    public let chunkSoftTimeout: Duration
    /// 整个文档语义分析总超时（默认 20 秒）。
    public let totalTimeout: Duration
    /// 单块输出预留 token（按紧凑 reason 估算）。
    private let reservedOutputTokens: Int = 640
    /// Schema 固定提示开销估算。
    private let estimatedSchemaTokens: Int = 260

    public init(
        chunkSoftTimeout: Duration = .seconds(8),
        totalTimeout: Duration = .seconds(20)
    ) {
        self.chunkSoftTimeout = chunkSoftTimeout
        self.totalTimeout = totalTimeout
    }

    public func detailedAvailability() async -> DetailedEngineAvailability {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return .available
        case let .unavailable(reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(.deviceNotEligible)
            case .appleIntelligenceNotEnabled:
                return .unavailable(.appleIntelligenceNotEnabled)
            case .modelNotReady:
                return .unavailable(.modelNotReady)
            @unknown default:
                return .unavailable(.aiUnavailable(message: "Apple Intelligence 当前不可用"))
            }
        }
    }

    public func availability() async -> EngineAvailability {
        await detailedAvailability().engineAvailability
    }

    public func prewarm() async {
        let model = SystemLanguageModel(useCase: .general)
        guard model.isAvailable else { return }
        let defaultPrompt = SemanticPromptBuilder.build(preset: nil, customDirective: nil)
        let session = LanguageModelSession(model: model, instructions: defaultPrompt.instructions)
        session.prewarm()
        BlinkLog.redaction.debug("foundation models session prewarmed")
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

    // MARK: - 极简候选节点决策编排（SemanticDecisionEngine）

    private func executeNodeDecisions(
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        // 新架构优先路径：基于纯图关系还原的 `AIProjection` + 强类型分组 `@Generable`。
        if let projection = input.richAIProjection ?? input.aiProjection, projection.hasDecisionContent {
            await executeProjectionDecisions(
                projection: projection,
                compactFallback: input.aiProjection,
                input: input,
                continuation: continuation
            )
            return
        }

        guard !input.sceneGraph.candidatesByID.isEmpty else { return }

        let availabilityStatus = await detailedAvailability()
        if case let .unavailable(reason) = availabilityStatus {
            continuation.yield(.degraded(reason))
            return
        }

        let model = SystemLanguageModel(useCase: .general)
        let decisionBudget = computeDecisionChunkTokenBudget(model: model, prompt: input.prompt)
        let chunks = SceneGraphChunker.makeChunks(
            sceneGraph: input.sceneGraph,
            maxTokensPerChunk: decisionBudget
        )
        guard !chunks.isEmpty else { return }

        let clock = ContinuousClock()
        let totalDeadline = clock.now + totalTimeout
        var skippedLineIndices: Set<Int> = []
        var abortedByFatalDegrade = false

        for chunk in chunks {
            if Task.isCancelled || abortedByFatalDegrade { break }

            let remaining = totalDeadline - clock.now
            if remaining <= .zero {
                BlinkLog.redaction.warning("foundation models node decisions reached total timeout")
                continuation.yield(.degraded(.timeout))
                break
            }

            let effectiveTimeout = remaining < chunkSoftTimeout ? remaining : chunkSoftTimeout
            let outcome = await runSingleDecisionChunk(
                chunk: chunk,
                model: model,
                input: input,
                timeout: effectiveTimeout,
                allowRateLimitRetry: true
            )

            switch outcome {
            case let .decisions(batch):
                if !batch.isEmpty {
                    continuation.yield(.decisions(batch))
                }
            case .guardrailSkipped:
                skippedLineIndices.formUnion(chunk.lineIndices)
                if !chunk.candidateNodeIDs.isEmpty {
                    continuation.yield(.skippedNodeIDs(chunk.candidateNodeIDs, reason: "系统安全策略跳过该片段，请人工检查"))
                }
            case let .stopWithDegrade(reason):
                continuation.yield(.degraded(reason))
                abortedByFatalDegrade = true
            case .cancelled:
                abortedByFatalDegrade = true
            }
        }

        if !skippedLineIndices.isEmpty, !Task.isCancelled {
            continuation.yield(.degraded(.guardrailSkippedLines(indices: skippedLineIndices.sorted())))
        }
    }

    private enum ProjectionChunkOutcome {
        case envelope(ParsedDecisionEnvelope)
        case guardrailSkipped
        case stopWithDegrade(DegradeReason)
        case cancelled
    }

    private func executeProjectionDecisions(
        projection: AIProjection,
        compactFallback: AIProjection?,
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        let availabilityStatus = await detailedAvailability()
        if case let .unavailable(reason) = availabilityStatus {
            continuation.yield(.degraded(reason))
            return
        }

        let model = SystemLanguageModel(useCase: .general)
        let budget = computeProjectionChunkTokenBudget(model: model, prompt: input.prompt)
        // 若 rich 档超出单块预算而 compact 档可单块装下，自动降档为 compact 以保留整页上下文。
        let activeProjection: AIProjection = {
            if let compactFallback,
               SemanticChunker.estimateTokenCount(projection.renderedText) > budget,
               SemanticChunker.estimateTokenCount(compactFallback.renderedText) <= budget
            {
                return compactFallback
            }
            return projection
        }()

        let chunks = activeProjection.makeChunks(maxTokensPerChunk: budget)
        guard !chunks.isEmpty else { return }

        let clock = ContinuousClock()
        let totalDeadline = clock.now + totalTimeout
        var skippedLineIndices: Set<Int> = []
        var abortedByFatalDegrade = false

        for chunk in chunks {
            if Task.isCancelled || abortedByFatalDegrade { break }
            let remaining = totalDeadline - clock.now
            if remaining <= .zero {
                continuation.yield(.degraded(.timeout))
                break
            }

            let effectiveTimeout = remaining < chunkSoftTimeout ? remaining : chunkSoftTimeout
            let outcome = await runSingleProjectionChunk(
                chunk: chunk,
                projection: activeProjection,
                model: model,
                input: input,
                timeout: effectiveTimeout,
                allowRateLimitRetry: true
            )

            switch outcome {
            case let .envelope(env):
                guard env.parseStatus.isUsable else {
                    continuation.yield(.degraded(.semanticError(message: "端侧模型返回的决策结构不完整或非法")))
                    abortedByFatalDegrade = true
                    continue
                }
                if !env.isEmpty {
                    continuation.yield(.envelope(env))
                }
            case .guardrailSkipped:
                skippedLineIndices.formUnion(chunk.lineIndices)
            case let .stopWithDegrade(reason):
                continuation.yield(.degraded(reason))
                abortedByFatalDegrade = true
            case .cancelled:
                abortedByFatalDegrade = true
            }
        }

        if !skippedLineIndices.isEmpty, !Task.isCancelled {
            continuation.yield(.degraded(.guardrailSkippedLines(indices: skippedLineIndices.sorted())))
        }
    }

    private func runSingleProjectionChunk(
        chunk: AIProjectionChunk,
        projection: AIProjection,
        model: SystemLanguageModel,
        input: SemanticDecisionInput,
        timeout: Duration,
        allowRateLimitRetry: Bool
    ) async -> ProjectionChunkOutcome {
        if Task.isCancelled { return .cancelled }

        let userPrompt = AIProjection.formatUserPrompt(
            prompt: input.prompt,
            chunkText: chunk.text,
            allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
        )
        let instructions = AIProjection.systemInstructions

        do {
            let dto: GroupedNodeDecisionsDTO? = try await withThrowingTaskGroup(of: GroupedNodeDecisionsDTO?.self) { group in
                group.addTask {
                    let session = LanguageModelSession(model: model, instructions: instructions)
                    let options = Self.makeGreedyGenerationOptions()
                    let response = try await session.respond(
                        to: userPrompt,
                        generating: GroupedNodeDecisionsDTO.self,
                        options: options
                    )
                    return response.content
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return nil
                }
                guard let first = try await group.next() else {
                    group.cancelAll()
                    return nil
                }
                group.cancelAll()
                guard let resolvedDTO = first else {
                    throw ChunkTimeoutError.timedOut
                }
                return resolvedDTO
            }

            guard let dto else {
                return .stopWithDegrade(.semanticError(message: "端侧模型返回空决策，无法确认是否无敏感内容"))
            }
            let envelope = dto.toParsedEnvelope()
            guard envelope.parseStatus.isUsable else {
                return .stopWithDegrade(.semanticError(message: "端侧模型返回的决策结构不完整或非法"))
            }
            // chunk.lineIndices 包含结构投影的语境行；只有 rawFallbackLineIndices 才是需要模型回答的原始后备行。
            let expectedIDs = Set(chunk.slotIDs).union(
                chunk.lineIndices.filter(projection.rawFallbackLineIndices.contains).map {
                    AIInputCompletenessValidator.rawLineID(for: $0)
                }
            )
            let reconciled = DecisionEnvelopeParser.reconcile(
                envelope,
                expectedIDs: expectedIDs,
                requireComplete: true
            )
            guard reconciled.parseStatus.isUsable else {
                return .stopWithDegrade(.semanticError(message: "端侧模型未覆盖本片段全部决策节点"))
            }
            return .envelope(reconciled)
        } catch {
            switch classifyError(error) {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .stopWithDegrade(.timeout)
            case .unsupportedLanguage:
                return .stopWithDegrade(.unsupportedLanguage)
            case .guardrailOrRefusal:
                return .guardrailSkipped
            case .transientResourceLimit:
                if allowRateLimitRetry {
                    do {
                        try await Task.sleep(for: .milliseconds(350))
                    } catch {
                        return .cancelled
                    }
                    return await runSingleProjectionChunk(
                        chunk: chunk,
                        projection: projection,
                        model: model,
                        input: input,
                        timeout: timeout,
                        allowRateLimitRetry: false
                    )
                }
                return .stopWithDegrade(.rateLimitedOrBusy)
            case .contextWindowExceeded:
                return .stopWithDegrade(.semanticError(message: "当前页面内容超出端侧模型上下文上限"))
            case let .other(message):
                return .stopWithDegrade(.semanticError(message: message))
            }
        }
    }

    private func computeProjectionChunkTokenBudget(
        model: SystemLanguageModel,
        prompt: ResolvedPrompt
    ) -> Int {
        let contextSize = model.contextSize
        let instructionsTokens = SemanticChunker.estimateTokenCount(AIProjection.systemInstructions)
        let headerTokens = SemanticChunker.estimateTokenCount(
            AIProjection.formatUserPrompt(prompt: prompt, chunkText: "", allowsExplicitKeepOverride: true)
        )
        // 分组 @Generable Schema + 预期输出预留约 520 tokens。
        let overhead = instructionsTokens + headerTokens + 520
        let remaining = max(256, contextSize - overhead)
        return max(256, Int(Double(remaining) * 0.72))
    }

    private enum DecisionChunkOutcome {
        case decisions([NodeDecision])
        case guardrailSkipped
        case stopWithDegrade(DegradeReason)
        case cancelled
    }

    private func runSingleDecisionChunk(
        chunk: SceneGraphChunk,
        model: SystemLanguageModel,
        input: SemanticDecisionInput,
        timeout: Duration,
        allowRateLimitRetry: Bool
    ) async -> DecisionChunkOutcome {
        if Task.isCancelled { return .cancelled }

        let userPrompt = StructuredPromptSerializer.formatDecisionPrompt(
            prompt: input.prompt,
            sceneText: chunk.text,
            allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
        )
        let instructions = StructuredPromptSerializer.compactDecisionSystemInstructions

        do {
            let hits: [String] = try await withThrowingTaskGroup(of: [String]?.self) { group in
                group.addTask {
                    let session = LanguageModelSession(model: model, instructions: instructions)
                    let options = Self.makeGreedyGenerationOptions()
                    let response = try await session.respond(
                        to: userPrompt,
                        generating: CompactNodeDecisionsDTO.self,
                        options: options
                    )
                    return response.content.hits
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return nil
                }
                guard let first = try await group.next() else {
                    group.cancelAll()
                    return []
                }
                group.cancelAll()
                guard let resolvedHits = first else {
                    throw ChunkTimeoutError.timedOut
                }
                return resolvedHits
            }

            return .decisions(CompactDecisionParser.parseTokens(hits))
        } catch {
            switch classifyError(error) {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .stopWithDegrade(.timeout)
            case .unsupportedLanguage:
                return .stopWithDegrade(.unsupportedLanguage)
            case .guardrailOrRefusal:
                return .guardrailSkipped
            case .transientResourceLimit:
                if allowRateLimitRetry {
                    do {
                        try await Task.sleep(for: .milliseconds(350))
                    } catch {
                        return .cancelled
                    }
                    return await runSingleDecisionChunk(
                        chunk: chunk,
                        model: model,
                        input: input,
                        timeout: timeout,
                        allowRateLimitRetry: false
                    )
                }
                return .stopWithDegrade(.rateLimitedOrBusy)
            case .contextWindowExceeded:
                return .stopWithDegrade(.semanticError(message: "当前页面内容超出端侧模型上下文上限"))
            case let .other(message):
                return .stopWithDegrade(.semanticError(message: message))
            }
        }
    }

    private func computeDecisionChunkTokenBudget(
        model: SystemLanguageModel,
        prompt: ResolvedPrompt
    ) -> Int {
        let contextSize = model.contextSize
        let instructionsTokens = SemanticChunker.estimateTokenCount(StructuredPromptSerializer.compactDecisionSystemInstructions)
        let headerTokens = SemanticChunker.estimateTokenCount(
            StructuredPromptSerializer.formatDecisionPrompt(prompt: prompt, sceneText: "", allowsExplicitKeepOverride: true)
        )
        // 极简节点编码输出上限仅需约 160 tokens（实际通常 8–25 tokens）。
        let overhead = instructionsTokens + headerTokens + 160 + 120
        let remaining = max(256, contextSize - overhead)
        return max(256, Int(Double(remaining) * 0.75))
    }

    // MARK: - 核心推理编排

    private enum ErrorDisposition {
        case guardrailOrRefusal
        case contextWindowExceeded
        case unsupportedLanguage
        case transientResourceLimit
        case timedOut
        case cancelled
        case other(String)
    }

    private enum ChunkTimeoutError: Error {
        case timedOut
    }

    private func executeAnalysis(
        input: SemanticInput,
        continuation: AsyncThrowingStream<SemanticEngineEvent, Error>.Continuation
    ) async {
        guard !input.lines.isEmpty else { return }

        let availabilityStatus = await detailedAvailability()
        if case let .unavailable(reason) = availabilityStatus {
            continuation.yield(.degraded(reason))
            return
        }

        let model = SystemLanguageModel(useCase: .general)
        let chunkTokenBudget = await computeChunkTokenBudget(model: model, prompt: input.prompt)
        let initialChunks = SemanticChunker.makeChunks(
            lines: input.lines,
            maxTokensPerChunk: chunkTokenBudget,
            overlapLines: 1
        )

        let clock = ContinuousClock()
        let totalDeadline = clock.now + totalTimeout
        var skippedLineIndices: Set<Int> = []
        var abortedByFatalDegrade = false

        for chunk in initialChunks {
            if Task.isCancelled || abortedByFatalDegrade {
                break
            }

            let remaining = totalDeadline - clock.now
            if remaining <= .zero {
                BlinkLog.redaction.warning("semantic analysis reached total timeout")
                continuation.yield(.degraded(.timeout))
                break
            }

            let outcome = await processChunkWithRecovery(
                chunk: chunk,
                model: model,
                prompt: input.prompt,
                totalDeadline: totalDeadline,
                allowRateLimitRetry: true,
                skippedLines: &skippedLineIndices,
                continuation: continuation
            )

            switch outcome {
            case .completed:
                continue
            case let .stopWithDegrade(reason):
                continuation.yield(.degraded(reason))
                abortedByFatalDegrade = true
            case .cancelled:
                abortedByFatalDegrade = true
            }
        }

        if !skippedLineIndices.isEmpty, !Task.isCancelled {
            let sorted = skippedLineIndices.sorted()
            continuation.yield(.degraded(.guardrailSkippedLines(indices: sorted)))
        }
    }

    private enum ChunkRecoveryOutcome {
        case completed
        case stopWithDegrade(DegradeReason)
        case cancelled
    }

    /// 对单个块执行串行推理，并在遇到护栏/拒答/上下文超限/频控时按降级矩阵递归拆分或退避重试。
    private func processChunkWithRecovery(
        chunk: [NumberedLine],
        model: SystemLanguageModel,
        prompt: ResolvedPrompt,
        totalDeadline: ContinuousClock.Instant,
        allowRateLimitRetry: Bool,
        skippedLines: inout Set<Int>,
        continuation: AsyncThrowingStream<SemanticEngineEvent, Error>.Continuation
    ) async -> ChunkRecoveryOutcome {
        guard !chunk.isEmpty else { return .completed }
        if Task.isCancelled { return .cancelled }

        let clock = ContinuousClock()
        let remainingTotal = totalDeadline - clock.now
        if remainingTotal <= .zero {
            return .stopWithDegrade(.timeout)
        }

        let effectiveTimeout = remainingTotal < chunkSoftTimeout ? remainingTotal : chunkSoftTimeout

        do {
            try await runSingleChunkStream(
                chunk: chunk,
                model: model,
                prompt: prompt,
                timeout: effectiveTimeout,
                onFindings: { batch in
                    continuation.yield(.findings(batch))
                }
            )
            return .completed
        } catch {
            switch classifyError(error) {
            case .cancelled:
                return .cancelled

            case .timedOut:
                BlinkLog.redaction.warning("semantic chunk timed out")
                return .stopWithDegrade(.timeout)

            case .unsupportedLanguage:
                BlinkLog.redaction.warning("semantic engine reported unsupported language or locale")
                return .stopWithDegrade(.unsupportedLanguage)

            case .transientResourceLimit:
                if allowRateLimitRetry {
                    BlinkLog.redaction.warning("semantic engine rate limited or busy, backing off once")
                    do {
                        try await Task.sleep(for: .milliseconds(400))
                    } catch {
                        return .cancelled
                    }
                    return await processChunkWithRecovery(
                        chunk: chunk,
                        model: model,
                        prompt: prompt,
                        totalDeadline: totalDeadline,
                        allowRateLimitRetry: false,
                        skippedLines: &skippedLines,
                        continuation: continuation
                    )
                }
                return .stopWithDegrade(.rateLimitedOrBusy)

            case .guardrailOrRefusal:
                // 护栏或拒答：多行块二分拆分重试；单行仍被拦截则跳过并记录行号。
                if chunk.count > 1 {
                    let mid = chunk.count / 2
                    let left = Array(chunk[..<mid])
                    let right = Array(chunk[mid...])
                    BlinkLog.redaction.info("guardrail triggered on chunk of \(chunk.count) lines, bisecting")

                    let leftResult = await processChunkWithRecovery(
                        chunk: left,
                        model: model,
                        prompt: prompt,
                        totalDeadline: totalDeadline,
                        allowRateLimitRetry: allowRateLimitRetry,
                        skippedLines: &skippedLines,
                        continuation: continuation
                    )
                    if case .completed = leftResult {
                        return await processChunkWithRecovery(
                            chunk: right,
                            model: model,
                            prompt: prompt,
                            totalDeadline: totalDeadline,
                            allowRateLimitRetry: allowRateLimitRetry,
                            skippedLines: &skippedLines,
                            continuation: continuation
                        )
                    }
                    return leftResult
                } else {
                    let lineIndex = chunk[0].index
                    skippedLines.insert(lineIndex)
                    BlinkLog.redaction.warning("guardrail skipped single line \(lineIndex)")
                    continuation.yield(.skippedLines(indices: [lineIndex], reason: "系统安全策略跳过该行，请人工检查"))
                    return .completed
                }

            case .contextWindowExceeded:
                // 上下文超限：多行减半重试；单行按字符窗口切半重试。
                if chunk.count > 1 {
                    let mid = chunk.count / 2
                    let left = Array(chunk[..<mid])
                    let right = Array(chunk[mid...])
                    BlinkLog.redaction.info("context window exceeded on chunk of \(chunk.count) lines, splitting")

                    let leftResult = await processChunkWithRecovery(
                        chunk: left,
                        model: model,
                        prompt: prompt,
                        totalDeadline: totalDeadline,
                        allowRateLimitRetry: allowRateLimitRetry,
                        skippedLines: &skippedLines,
                        continuation: continuation
                    )
                    if case .completed = leftResult {
                        return await processChunkWithRecovery(
                            chunk: right,
                            model: model,
                            prompt: prompt,
                            totalDeadline: totalDeadline,
                            allowRateLimitRetry: allowRateLimitRetry,
                            skippedLines: &skippedLines,
                            continuation: continuation
                        )
                    }
                    return leftResult
                } else {
                    let line = chunk[0]
                    let chars = Array(line.text)
                    guard chars.count > 80 else {
                        BlinkLog.redaction.warning("single short line still exceeded context window, skipping line \(line.index)")
                        return .completed
                    }
                    let mid = chars.count / 2
                    let leftLine = NumberedLine(index: line.index, text: String(chars[..<mid]))
                    let rightLine = NumberedLine(index: line.index, text: String(chars[mid...]))
                    let leftResult = await processChunkWithRecovery(
                        chunk: [leftLine],
                        model: model,
                        prompt: prompt,
                        totalDeadline: totalDeadline,
                        allowRateLimitRetry: allowRateLimitRetry,
                        skippedLines: &skippedLines,
                        continuation: continuation
                    )
                    if case .completed = leftResult {
                        return await processChunkWithRecovery(
                            chunk: [rightLine],
                            model: model,
                            prompt: prompt,
                            totalDeadline: totalDeadline,
                            allowRateLimitRetry: allowRateLimitRetry,
                            skippedLines: &skippedLines,
                            continuation: continuation
                        )
                    }
                    return leftResult
                }

            case let .other(message):
                BlinkLog.redaction.error("semantic inference failed: \(message)")
                return .stopWithDegrade(.semanticError(message: message))
            }
        }
    }

    /// 在独立无状态 `LanguageModelSession` 中流式执行单块推理，并施加软超时控制。
    private func runSingleChunkStream(
        chunk: [NumberedLine],
        model: SystemLanguageModel,
        prompt: ResolvedPrompt,
        timeout: Duration,
        onFindings: @escaping @Sendable ([SemanticFinding]) -> Void
    ) async throws {
        let chunkPrompt = SemanticPromptBuilder.formatChunkPrompt(prompt: prompt, lines: chunk)
        let instructions = prompt.instructions

        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                let session = LanguageModelSession(model: model, instructions: instructions)
                let options = Self.makeGreedyGenerationOptions()
                let stream = session.streamResponse(
                    to: chunkPrompt,
                    generating: RedactionAnalysis.self,
                    options: options
                )

                var emittedCount = 0
                var lastPartialFindings: [SemanticFindingDTO.PartiallyGenerated] = []

                for try await snapshot in stream {
                    try Task.checkCancellation()
                    guard let partials = snapshot.content.findings else {
                        continue
                    }
                    lastPartialFindings = partials

                    // 除末尾可能仍在增量生成的元素外，前面的元素均已生成完毕，立即边推理边上屏。
                    let finalizedUpperBound = max(emittedCount, partials.count - 1)
                    if finalizedUpperBound > emittedCount {
                        let newlyFinalized = Self.extractCompleteFindings(
                            from: partials[emittedCount ..< finalizedUpperBound]
                        )
                        emittedCount = finalizedUpperBound
                        if !newlyFinalized.isEmpty {
                            onFindings(newlyFinalized)
                        }
                    }
                }

                // 流结束后补齐末尾最后一条完整结果。
                if lastPartialFindings.count > emittedCount {
                    let trailing = Self.extractCompleteFindings(
                        from: lastPartialFindings[emittedCount ..< lastPartialFindings.count]
                    )
                    if !trailing.isEmpty {
                        onFindings(trailing)
                    }
                }

                return true
            }

            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }

            guard let finishedInTime = try await group.next() else {
                group.cancelAll()
                return
            }
            group.cancelAll()
            if !finishedInTime {
                throw ChunkTimeoutError.timedOut
            }
        }
    }

    private static func extractCompleteFindings(
        from slice: ArraySlice<SemanticFindingDTO.PartiallyGenerated>
    ) -> [SemanticFinding] {
        slice.compactMap { item in
            guard let lineIndex = item.lineIndex,
                  let exactText = item.exactText,
                  let category = item.category
            else {
                return nil
            }
            let trimmedText = exactText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { return nil }
            let reason = (item.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return SemanticFinding(
                lineIndex: lineIndex,
                exactText: trimmedText,
                category: category.sensitiveCategory,
                reason: reason.isEmpty ? "AI 语义识别" : reason
            )
        }
    }

    private func computeChunkTokenBudget(
        model: SystemLanguageModel,
        prompt: ResolvedPrompt
    ) async -> Int {
        let contextSize = model.contextSize
        var overheadTokens = estimatedSchemaTokens + reservedOutputTokens

        let headerSample = SemanticPromptBuilder.formatChunkPrompt(prompt: prompt, lines: [])
        if #available(macOS 26.4, *) {
            let instructionsTokens = (try? await model.tokenCount(for: Instructions(prompt.instructions)))
                ?? SemanticChunker.estimateTokenCount(prompt.instructions)
            let headerTokens = (try? await model.tokenCount(for: Prompt(headerSample)))
                ?? SemanticChunker.estimateTokenCount(headerSample)
            let schemaTokens = (try? await model.tokenCount(for: RedactionAnalysis.generationSchema))
                ?? estimatedSchemaTokens
            overheadTokens = instructionsTokens + headerTokens + schemaTokens + reservedOutputTokens
        } else {
            overheadTokens += SemanticChunker.estimateTokenCount(prompt.instructions)
            overheadTokens += SemanticChunker.estimateTokenCount(headerSample)
        }

        let remaining = max(256, contextSize - overheadTokens)
        return max(256, Int(Double(remaining) * 0.7))
    }

    /// 兼容 macOS 26 SDK（`sampling:`）与 macOS 27 SDK（`samplingMode:`）的贪婪解码配置。
    private static func makeGreedyGenerationOptions() -> GenerationOptions {
        #if compiler(>=6.4)
        GenerationOptions(samplingMode: .greedy)
        #else
        GenerationOptions(sampling: .greedy)
        #endif
    }

    private func classifyError(_ error: Error) -> ErrorDisposition {
        if error is CancellationError {
            return .cancelled
        }
        if error is ChunkTimeoutError {
            return .timedOut
        }

        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            if let lmError = error as? LanguageModelError {
                switch lmError {
                case .guardrailViolation, .refusal:
                    return .guardrailOrRefusal
                case .contextSizeExceeded:
                    return .contextWindowExceeded
                case .unsupportedLanguageOrLocale:
                    return .unsupportedLanguage
                case .rateLimited:
                    return .transientResourceLimit
                case .timeout:
                    return .timedOut
                case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide:
                    return .other(lmError.localizedDescription)
                @unknown default:
                    return .other(lmError.localizedDescription)
                }
            }
            if error is SystemLanguageModel.Error {
                return .transientResourceLimit
            }
            if let sessionError = error as? LanguageModelSession.Error {
                switch sessionError {
                case .concurrentRequests:
                    return .transientResourceLimit
                case .transcriptMutationWhileResponding:
                    return .other(sessionError.localizedDescription)
                @unknown default:
                    return .other(sessionError.localizedDescription)
                }
            }
        }
        #endif

        if let genError = error as? LanguageModelSession.GenerationError {
            switch genError {
            case .guardrailViolation, .refusal:
                return .guardrailOrRefusal
            case .exceededContextWindowSize:
                return .contextWindowExceeded
            case .unsupportedLanguageOrLocale:
                return .unsupportedLanguage
            case .assetsUnavailable, .rateLimited, .concurrentRequests:
                return .transientResourceLimit
            case .unsupportedGuide, .decodingFailure:
                return .other(genError.localizedDescription)
            @unknown default:
                return .other(genError.localizedDescription)
            }
        }

        return .other(error.localizedDescription)
    }
}
