import Foundation
import MLXLLM
import MLXLMCommon
import BlinkCore
import BlinkRedaction
import OSLog

/// 基于 Apple `mlx-swift-lm` 的内嵌离线语义打码与极简节点决策引擎（`EngineID.mlxText`）。
/// 模型完全运行在 Apple Silicon 统一内存，无须系统开启 Apple Intelligence；
/// 未下载模型时返回清晰指引，已下载时缓存模型并在空闲 5 分钟后自动释放内存。
public final class MLXTextEngine: ReportingSemanticRedactionEngine, SemanticDecisionEngine, Sendable {
    public let id: EngineID = .mlxText
    public var requiresSoMImage: Bool { false }

    public static let notDownloadedMessage = "内嵌本地模型尚未下载，请在设置 → AI 与预设中一键下载"

    public let modelManager: MLXModelManager
    private let configProvider: @Sendable () async -> EmbeddedModelConfig
    let chunkTokenBudget: Int
    let maxOutputTokens: Int
    public let decisionMaxOutputTokens: Int

    public init(
        modelManager: MLXModelManager,
        configProvider: @escaping @Sendable () async -> EmbeddedModelConfig = { .default },
        chunkTokenBudget: Int = 1200,
        maxOutputTokens: Int = 512,
        decisionMaxOutputTokens: Int = 128
    ) {
        self.modelManager = modelManager
        self.configProvider = configProvider
        self.chunkTokenBudget = max(256, chunkTokenBudget)
        self.maxOutputTokens = max(128, maxOutputTokens)
        self.decisionMaxOutputTokens = max(16, decisionMaxOutputTokens)
    }

    public func detailedAvailability() async -> DetailedEngineAvailability {
        let config = await configProvider()
        return await availability(for: config)
    }

    public func availability() async -> EngineAvailability {
        await detailedAvailability().engineAvailability
    }

    public func prewarm() async {
        let config = await configProvider()
        guard await modelManager.installedDirectory(for: config.selectedModelID) != nil else {
            return
        }
        do {
            _ = try await modelManager.loadContainer(for: config.selectedModelID)
            await modelManager.scheduleIdleUnload()
            BlinkLog.redaction.debug("embedded mlx model prewarmed: \(config.selectedModelID)")
        } catch {
            BlinkLog.redaction.warning("failed to prewarm embedded mlx model: \(error.localizedDescription)")
        }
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

    // MARK: - 极简节点决策推理执行（SemanticDecisionEngine）

    private enum DecisionGenerationError: LocalizedError {
        case unknownFailure

        var errorDescription: String? {
            "embedded mlx decision generation failed"
        }
    }

    private func executeNodeDecisions(
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        // 新架构优先路径：使用面向小模型的 `rich` 档关系还原投影 + 分组英文 JSON + 容错解析。
        if let projection = input.richAIProjection ?? input.aiProjection, projection.hasDecisionContent {
            await executeProjectionDecisions(
                projection: projection,
                input: input,
                continuation: continuation
            )
            return
        }

        guard !input.sceneGraph.candidatesByID.isEmpty else { return }
        if Task.isCancelled { return }

        let config: EmbeddedModelConfig
        if let overrideConfig = input.embeddedModelConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        if case let .unavailable(reason) = await availability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }

        if Task.isCancelled { return }

        let container: ModelContainer
        do {
            container = try await modelManager.loadContainer(for: config.selectedModelID)
        } catch is CancellationError {
            return
        } catch {
            BlinkLog.redaction.error("failed to load embedded mlx model: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: "内嵌模型加载失败：\(error.localizedDescription)")))
            return
        }

        defer {
            Task {
                await self.modelManager.scheduleIdleUnload()
            }
        }

        let chunks = SceneGraphChunker.makeChunks(
            sceneGraph: input.sceneGraph,
            maxTokensPerChunk: chunkTokenBudget
        )
        guard !chunks.isEmpty else { return }

        let systemInstructions = StructuredPromptSerializer.compactDecisionSystemInstructions
        var failedChunkCount = 0

        for chunk in chunks {
            if Task.isCancelled { return }
            guard !chunk.candidateNodeIDs.isEmpty else { continue }

            let userPrompt = StructuredPromptSerializer.formatDecisionPrompt(
                prompt: input.prompt,
                sceneText: chunk.text,
                allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
            )

            do {
                let decisions = try await decideChunkWithSingleRetry(
                    container: container,
                    systemInstructions: systemInstructions,
                    userPrompt: userPrompt,
                    sceneGraph: input.sceneGraph,
                    allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
                )
                if !decisions.isEmpty {
                    continuation.yield(.decisions(decisions))
                }
            } catch is CancellationError {
                return
            } catch {
                failedChunkCount += 1
                BlinkLog.redaction.warning("embedded mlx decision chunk failed after retry: \(error.localizedDescription)")
            }
        }

        if failedChunkCount > 0, !Task.isCancelled {
            continuation.yield(.degraded(.semanticError(message: "内嵌模型有 \(failedChunkCount) 个场景片段未能完成节点决策，已保留其余识别结果")))
        }
    }

    private func executeProjectionDecisions(
        projection: AIProjection,
        input: SemanticDecisionInput,
        continuation: AsyncThrowingStream<SemanticDecisionEvent, Error>.Continuation
    ) async {
        if Task.isCancelled { return }

        let config: EmbeddedModelConfig
        if let overrideConfig = input.embeddedModelConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        if case let .unavailable(reason) = await availability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }
        if Task.isCancelled { return }

        let container: ModelContainer
        do {
            container = try await modelManager.loadContainer(for: config.selectedModelID)
        } catch is CancellationError {
            return
        } catch {
            BlinkLog.redaction.error("failed to load embedded mlx model: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: "内嵌模型加载失败：\(error.localizedDescription)")))
            return
        }

        defer {
            Task {
                await self.modelManager.scheduleIdleUnload()
            }
        }

        let chunks = projection.makeChunks(maxTokensPerChunk: chunkTokenBudget)
        guard !chunks.isEmpty else { return }

        var failedChunkCount = 0
        for chunk in chunks {
            if Task.isCancelled { return }
            guard !chunk.text.isEmpty else { continue }

            let userPrompt = AIProjection.formatUserPrompt(
                prompt: input.prompt,
                chunkText: chunk.text,
                allowsExplicitKeepOverride: input.allowsExplicitKeepOverride
            )
            let decisionItemCount = chunk.slotIDs.count + chunk.lineIndices.count
            let dynamicMaxTokens = min(512, max(decisionMaxOutputTokens, 96 + 8 * decisionItemCount))

            do {
                let rawOutput = try await generateText(
                    container: container,
                    systemInstructions: AIProjection.systemInstructions,
                    userPrompt: userPrompt,
                    maxTokens: dynamicMaxTokens
                )
                guard !rawOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    failedChunkCount += 1
                    continue
                }
                let envelope = DecisionEnvelopeParser.parse(rawOutput)
                guard envelope.parseStatus.isUsable else {
                    failedChunkCount += 1
                    BlinkLog.redaction.warning("embedded mlx projection output was invalid: \(rawOutput.prefix(80))")
                    continue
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
                    failedChunkCount += 1
                    continue
                }
                if !reconciled.isEmpty {
                    continuation.yield(.envelope(reconciled))
                }
            } catch is CancellationError {
                return
            } catch {
                failedChunkCount += 1
                BlinkLog.redaction.warning("embedded mlx projection chunk failed: \(error.localizedDescription)")
            }
        }

        if failedChunkCount > 0, !Task.isCancelled {
            continuation.yield(.degraded(.semanticError(message: "内嵌模型有 \(failedChunkCount) 个场景片段未能完成语义审查，已保留其余识别结果")))
        }
    }

    /// 对单个场景片段执行贪心节点决策码生成并解析；出错时重试 1 次后放弃该片段。
    private func decideChunkWithSingleRetry(
        container: ModelContainer,
        systemInstructions: String,
        userPrompt: String,
        sceneGraph: ScreenSceneGraph,
        allowsExplicitKeepOverride: Bool
    ) async throws -> [NodeDecision] {
        var lastError: Error?

        for attempt in 0 ..< 2 {
            try Task.checkCancellation()

            let promptForAttempt: String
            if attempt == 0 {
                promptForAttempt = userPrompt
            } else {
                promptForAttempt = "\(userPrompt)\n\n仅输出逗号分隔的紧凑节点编码（如 N1:p,F1:v,@T1.C3:f），无命中留空，勿加解释。"
            }

            do {
                let rawOutput = try await generateText(
                    container: container,
                    systemInstructions: systemInstructions,
                    userPrompt: promptForAttempt,
                    maxTokens: decisionMaxOutputTokens
                )
                let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw DecisionGenerationError.unknownFailure
                }
                let parsed = CompactDecisionParser.parse(rawOutput)
                if parsed.isEmpty,
                   !["none", "null", "无", "[]", "{}"].contains(trimmed.lowercased())
                {
                    throw DecisionGenerationError.unknownFailure
                }
                return Self.filterParsedDecisions(
                    parsed,
                    sceneGraph: sceneGraph,
                    allowsExplicitKeepOverride: allowsExplicitKeepOverride
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                BlinkLog.redaction.debug("embedded mlx decision attempt \(attempt + 1) failed: \(error.localizedDescription)")
            }
        }

        throw lastError ?? DecisionGenerationError.unknownFailure
    }

    /// 过滤模型输出中的无效节点 ID 及未授权的 `.keep` 豁免决策。
    static func filterParsedDecisions(
        _ decisions: [NodeDecision],
        sceneGraph: ScreenSceneGraph,
        allowsExplicitKeepOverride: Bool
    ) -> [NodeDecision] {
        decisions.filter { decision in
            let isKnownNode = sceneGraph.candidatesByID[decision.nodeID] != nil
                || sceneGraph.tableColumnsByID[decision.nodeID] != nil
            guard isKnownNode else { return false }
            if decision.action == .keep, !allowsExplicitKeepOverride {
                return false
            }
            return true
        }
    }

    // MARK: - 内部推理执行（向后兼容旧文本分析协议）

    private func availability(for config: EmbeddedModelConfig) async -> DetailedEngineAvailability {
        if await modelManager.installedDirectory(for: config.selectedModelID) != nil {
            return .available
        }
        return .unavailable(.aiUnavailable(message: Self.notDownloadedMessage))
    }

    private func executeAnalysis(
        input: SemanticInput,
        continuation: AsyncThrowingStream<SemanticEngineEvent, Error>.Continuation
    ) async {
        guard !input.lines.isEmpty else { return }

        let config: EmbeddedModelConfig
        if let overrideConfig = input.embeddedModelConfig {
            config = overrideConfig
        } else {
            config = await configProvider()
        }
        if case let .unavailable(reason) = await availability(for: config) {
            continuation.yield(.degraded(reason))
            return
        }

        let container: ModelContainer
        do {
            container = try await modelManager.loadContainer(for: config.selectedModelID)
        } catch is CancellationError {
            return
        } catch {
            BlinkLog.redaction.error("failed to load embedded mlx model: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: "内嵌模型加载失败：\(error.localizedDescription)")))
            return
        }

        defer {
            Task {
                await self.modelManager.scheduleIdleUnload()
            }
        }

        let systemInstructions = "\(input.prompt.instructions)\n\n\(SemanticResponseParser.jsonOutputFormatInstruction)"
        let chunks = SemanticChunker.makeChunks(
            lines: input.lines,
            maxTokensPerChunk: chunkTokenBudget,
            overlapLines: 1
        )

        var failedChunkCount = 0

        for chunk in chunks {
            if Task.isCancelled { return }
            let chunkPrompt = SemanticPromptBuilder.formatChunkPrompt(prompt: input.prompt, lines: chunk)

            do {
                let findings = try await analyzeChunkWithSingleRetry(
                    container: container,
                    systemInstructions: systemInstructions,
                    userPrompt: chunkPrompt
                )
                if !findings.isEmpty {
                    continuation.yield(.findings(findings))
                }
            } catch is CancellationError {
                return
            } catch {
                failedChunkCount += 1
                BlinkLog.redaction.warning("embedded mlx chunk failed after retry: \(error.localizedDescription)")
            }
        }

        if failedChunkCount > 0, !Task.isCancelled {
            continuation.yield(.degraded(.semanticError(message: "内嵌模型有 \(failedChunkCount) 个文本块未能解析结构化结果，已保留其余识别结果")))
        }
    }

    /// 对单个分块执行贪心生成并解析 JSON；出错（解析失败或推理异常）时重试 1 次后放弃该块。
    private func analyzeChunkWithSingleRetry(
        container: ModelContainer,
        systemInstructions: String,
        userPrompt: String
    ) async throws -> [SemanticFinding] {
        var lastError: Error?

        for attempt in 0 ..< 2 {
            try Task.checkCancellation()

            let promptForAttempt: String
            if attempt == 0 {
                promptForAttempt = userPrompt
            } else {
                promptForAttempt = "\(userPrompt)\n\n仅输出合法 JSON，例如 {\"findings\":[]}，勿加解释。"
            }

            do {
                let rawOutput = try await generateText(
                    container: container,
                    systemInstructions: systemInstructions,
                    userPrompt: promptForAttempt,
                    maxTokens: maxOutputTokens
                )
                return try SemanticResponseParser.parse(rawOutput)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                BlinkLog.redaction.debug("embedded mlx attempt \(attempt + 1) failed: \(error.localizedDescription)")
            }
        }

        throw lastError ?? SemanticResponseParseError.invalidJSONStructure("unknown error")
    }

    private func generateText(
        container: ModelContainer,
        systemInstructions: String,
        userPrompt: String,
        maxTokens: Int
    ) async throws -> String {
        let parameters = GenerateParameters(
            maxTokens: maxTokens,
            temperature: 0.0
        )
        // 为 Qwen3 等带思考模式的模板关闭冗长思考过程，显著提升端侧打码响应速度。
        let session = ChatSession(
            container,
            instructions: systemInstructions,
            generateParameters: parameters,
            additionalContext: ["enable_thinking": false]
        )

        var collected = ""
        for try await chunk in session.streamResponse(to: userPrompt) {
            try Task.checkCancellation()
            collected += chunk
        }
        return collected
    }
}
