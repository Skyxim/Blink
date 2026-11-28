import CoreGraphics
import Foundation
import MosaCore
import OSLog

// MARK: - 默认打码主管线

/// 默认端到端打码主管线：
/// 1. 并行执行 Vision 视觉检测与 Vision OCR；
/// 2. 快速通道（视觉 + 结构化规则 + 自定义关键词/正则）命中立即 `yield(.suggestions(..., stage: .fast))`；
/// 3. 按需执行高敏占位预处理与本地语义大模型流式分析，边推理边反查坐标并 `yield(.suggestions(..., stage: .semantic))`；
/// 4. 内置按 `(documentID, cropRect, ocrLanguages)` 键控的 OCR 缓存，支持辅助窗口修改 Prompt 后跳过快速通道极速重跑。
public actor DefaultRedactionPipeline: RedactionPipeline {
    private struct OCRCacheKey: Hashable, Sendable {
        let documentID: UUID
        let cropX: Int
        let cropY: Int
        let cropWidth: Int
        let cropHeight: Int
        let languages: [String]

        init(documentID: UUID, cropRect: PixelRect, languages: [String]) {
            self.documentID = documentID
            cropX = Int(cropRect.rect.minX.rounded())
            cropY = Int(cropRect.rect.minY.rounded())
            cropWidth = Int(cropRect.rect.width.rounded())
            cropHeight = Int(cropRect.rect.height.rounded())
            self.languages = languages
        }
    }

    private struct CachedDocumentState: Sendable {
        let ocrResult: OCRResult
        let highSensitivityMatches: [RuleMatch]
        let sceneGraph: ScreenSceneGraph
        let highSensitivityRects: [PixelRect]
        let sensitiveOriginals: [String]
    }

    private let ocrService: any OCRService
    private let visualDetector: any VisualDetector
    private let ruleEngine: RuleRedactionEngine
    private let nerDetector: NaturalLanguageNERDetector
    private let semanticEngine: (any SemanticRedactionEngine)?
    private let directDecisionEngine: (any SemanticDecisionEngine)?
    private let preRedactionGate: LocalPreRedactionGate
    private let maxCacheEntries: Int

    private var cache: [OCRCacheKey: CachedDocumentState] = [:]
    private var cacheOrder: [OCRCacheKey] = []

    public init(
        ocrService: any OCRService = VisionOCRService(),
        visualDetector: any VisualDetector = VisionVisualDetector(),
        ruleEngine: RuleRedactionEngine = RuleRedactionEngine(),
        nerDetector: NaturalLanguageNERDetector = NaturalLanguageNERDetector(),
        semanticEngine: (any SemanticRedactionEngine)? = SemanticEngineRouter(),
        maxCacheEntries: Int = 16,
        decisionEngine: (any SemanticDecisionEngine)? = nil,
        preRedactionGate: LocalPreRedactionGate = LocalPreRedactionGate()
    ) {
        self.ocrService = ocrService
        self.visualDetector = visualDetector
        self.ruleEngine = ruleEngine
        self.nerDetector = nerDetector
        self.semanticEngine = semanticEngine
        directDecisionEngine = decisionEngine
        self.preRedactionGate = preRedactionGate
        self.maxCacheEntries = max(1, maxCacheEntries)
    }

    /// 预热底层语义模型会话（建议在悬浮工具栏或辅助窗口展示时调用）。
    public func prewarmSemanticEngine() async {
        if let directDecisionEngine {
            await directDecisionEngine.prewarm()
        } else {
            await semanticEngine?.prewarm()
        }
    }

    /// 查询当前是否已为指定 `(documentID, cropRect, languages)` 缓存了 `ScreenSceneGraph`（便于诊断与单测验证）。
    public func cachedSceneGraph(
        documentID: UUID,
        cropRect: PixelRect,
        languages: [String]
    ) -> ScreenSceneGraph? {
        let key = OCRCacheKey(documentID: documentID, cropRect: cropRect, languages: languages)
        return cache[key]?.sceneGraph
    }

    /// 清理指定文档或全部 OCR 缓存（文档关闭或选区重置时调用）。
    public func clearCache(for documentID: UUID? = nil) {
        guard let documentID else {
            cache.removeAll()
            cacheOrder.removeAll()
            return
        }
        cache = cache.filter { $0.key.documentID != documentID }
        cacheOrder.removeAll { $0.documentID == documentID }
    }

    /// 便捷纯文本 OCR 复制接口（开启语言纠错，独立于打码流）。
    public nonisolated func recognizePlainText(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String] = ["zh-Hans", "zh-Hant", "en-US"]
    ) async throws -> String {
        try await ocrService.recognizePlainText(in: image, cropRect: cropRect, languages: languages)
    }

    public nonisolated func run(_ request: RedactionRequest) -> AsyncThrowingStream<RedactionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.executePipeline(request: request, continuation: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - 管线编排实现

    private func executePipeline(
        request: RedactionRequest,
        continuation: AsyncThrowingStream<RedactionEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let startInstant = clock.now

        let fullSize = CGSize(width: CGFloat(request.image.width), height: CGFloat(request.image.height))
        let effectiveCropRect = request.cropRect.clamped(to: fullSize)
        guard !effectiveCropRect.isEmpty else {
            continuation.yield(.finished(RedactionSummary(totalCount: 0, unlocatedCount: 0, durationMilliseconds: 0)))
            return
        }

        let cacheKey = OCRCacheKey(
            documentID: request.documentID,
            cropRect: effectiveCropRect,
            languages: request.config.ocrLanguages
        )

        var ocrResult = OCRResult(imageSize: fullSize, lines: [])
        var ruleMatchesForPlaceholder: [RuleMatch] = []
        var sceneGraph: ScreenSceneGraph?
        var highSensitivityRects: [PixelRect] = []
        var sensitiveOriginals: [String] = []
        var totalSuggestionIDs: Set<SuggestionID> = []
        var unlocatedFindings: [SemanticFinding] = []
        var skippedLineIndices: Set<Int> = []

        // 阶段一：OCR、快速通道与屏幕场景图构建（当 skipFastChannel = true 且缓存命中时直接复用缓存图，零重新构图开销）。
        if request.skipFastChannel, let cached = readCache(for: cacheKey) {
            ocrResult = cached.ocrResult
            ruleMatchesForPlaceholder = cached.highSensitivityMatches
            sceneGraph = cached.sceneGraph
            highSensitivityRects = cached.highSensitivityRects
            sensitiveOriginals = cached.sensitiveOriginals
            continuation.yield(.ocrCompleted(ocrResult))
            MosaLog.redaction.debug("reused cached ocr and scene graph for document \(request.documentID.uuidString)")
        } else {
            let ocrServiceRef = ocrService
            let visualDetectorRef = visualDetector

            // 并行执行视觉检测（除非跳过快速通道）与 Vision OCR。
            async let visualTask: [VisualDetection] = request.skipFastChannel
                ? []
                : runVisualDetectionSafely(
                    detector: visualDetectorRef,
                    image: request.image,
                    cropRect: effectiveCropRect,
                    config: request.config
                )

            async let ocrTask: Result<OCRResult, Error> = {
                do {
                    let result = try await ocrServiceRef.recognize(
                        in: request.image,
                        cropRect: effectiveCropRect,
                        languages: request.config.ocrLanguages,
                        usesLanguageCorrection: false
                    )
                    return .success(result)
                } catch {
                    return .failure(error)
                }
            }()

            let visualDetections = await visualTask
            let ocrOutcome = await ocrTask

            if Task.isCancelled { return }

            switch ocrOutcome {
            case let .success(result):
                ocrResult = result
                continuation.yield(.ocrCompleted(result))
            case let .failure(error):
                if error is CancellationError { return }
                MosaLog.redaction.error("ocr failed: \(error.localizedDescription)")
                continuation.yield(.degraded(.ocrFailed(message: error.localizedDescription)))
            }

            let ruleOutcome = ruleEngine.detect(in: ocrResult.lines, config: request.config)
            for invalidRegex in ruleOutcome.invalidCustomRegexes {
                continuation.yield(.degraded(.customRegexInvalid(pattern: invalidRegex.pattern)))
            }

            let rawHighSensitivityMatches = ruleOutcome.matches.filter { $0.category.sensitivityLevel == .high }

            // 先构建屏幕场景图，再用场景图同时赋能快速通道（跨区防误拼、NER 标签防误报、KV/表格结构直驱）。
            let builtSceneGraph = ScreenLayoutAnalyzer.analyze(
                ocrLines: ocrResult.lines,
                visualDetections: visualDetections,
                highSensitivityMatches: rawHighSensitivityMatches,
                fastRuleMatches: ruleOutcome.matches,
                imageSize: fullSize,
                cropRect: effectiveCropRect,
                hasCustomDirective: request.customDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            )
            sceneGraph = builtSceneGraph

            let regionSafeRuleMatches = StructuredFastMatcher.filterCrossRegionMatches(
                ruleOutcome.matches,
                in: builtSceneGraph,
                ocrLines: ocrResult.lines
            )
            ruleMatchesForPlaceholder = regionSafeRuleMatches.filter { $0.category.sensitivityLevel == .high }

            let nerMatches = nerDetector.detect(
                in: ocrResult.lines,
                config: request.config,
                sceneGraph: builtSceneGraph
            )
            let structuredFastMatches = StructuredFastMatcher.match(
                in: builtSceneGraph,
                ocrLines: ocrResult.lines,
                config: request.config
            )
            let combinedFastRuleMatches = regionSafeRuleMatches + nerMatches + structuredFastMatches

            let linesByIndex = Dictionary(uniqueKeysWithValues: ocrResult.lines.map { ($0.index, $0) })
            highSensitivityRects = ruleMatchesForPlaceholder.flatMap { match in
                match.spans.flatMap { span -> [PixelRect] in
                    guard let line = linesByIndex[span.lineIndex] else { return [] }
                    return line.pixelRects(for: span.range).filter { !$0.isEmpty }
                }
            }
            sensitiveOriginals = ruleMatchesForPlaceholder.map(\.matchedText)

            writeCache(
                CachedDocumentState(
                    ocrResult: ocrResult,
                    highSensitivityMatches: ruleMatchesForPlaceholder,
                    sceneGraph: builtSceneGraph,
                    highSensitivityRects: highSensitivityRects,
                    sensitiveOriginals: sensitiveOriginals
                ),
                for: cacheKey
            )

            if !request.skipFastChannel {
                let fastSuggestions = RedactionMerger.mergeFastChannel(
                    visualDetections: visualDetections,
                    ruleMatches: combinedFastRuleMatches,
                    ocrLines: ocrResult.lines,
                    clipRect: effectiveCropRect
                )
                for suggestion in fastSuggestions {
                    totalSuggestionIDs.insert(suggestion.id)
                }
                if !fastSuggestions.isEmpty {
                    continuation.yield(.suggestions(fastSuggestions, stage: .fast))
                }
            }
        }

        if Task.isCancelled { return }

        // 阶段二：语义决策通道（优先走统一的 SemanticDecisionEngine + NodeDecisionResolver，未实现新协议的旧引擎自动平滑回退）。
        let hasSemanticTarget = directDecisionEngine != nil || semanticEngine != nil
        if request.config.enableSemanticAI,
           hasSemanticTarget,
           let activeSceneGraph = sceneGraph,
           !ocrResult.lines.isEmpty || !activeSceneGraph.candidatesByID.isEmpty
        {
            await runSemanticStage(
                sceneGraph: activeSceneGraph,
                ocrLines: ocrResult.lines,
                highSensitivityMatches: ruleMatchesForPlaceholder,
                highSensitivityRects: highSensitivityRects,
                sensitiveOriginals: sensitiveOriginals,
                request: request,
                clipRect: effectiveCropRect,
                emittedIDs: &totalSuggestionIDs,
                unlocatedFindings: &unlocatedFindings,
                skippedLineIndices: &skippedLineIndices,
                continuation: continuation
            )
        }

        if Task.isCancelled { return }

        let elapsed = startInstant.duration(to: clock.now)
        let durationMs = Int(elapsed.components.seconds * 1000)
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        let summary = RedactionSummary(
            totalCount: totalSuggestionIDs.count,
            unlocatedCount: unlocatedFindings.count,
            durationMilliseconds: max(0, durationMs),
            skippedLineIndices: skippedLineIndices.sorted(),
            unlocatedFindings: unlocatedFindings
        )
        continuation.yield(.finished(summary))
    }

    private func runVisualDetectionSafely(
        detector: any VisualDetector,
        image: CGImage,
        cropRect: PixelRect,
        config: RedactionConfig
    ) async -> [VisualDetection] {
        do {
            return try await detector.detect(in: image, cropRect: cropRect, config: config)
        } catch is CancellationError {
            return []
        } catch {
            MosaLog.redaction.error("visual detector failed: \(error.localizedDescription)")
            return []
        }
    }

    private func runSemanticStage(
        sceneGraph: ScreenSceneGraph,
        ocrLines: [OCRLine],
        highSensitivityMatches: [RuleMatch],
        highSensitivityRects: [PixelRect],
        sensitiveOriginals: [String],
        request: RedactionRequest,
        clipRect: PixelRect,
        emittedIDs: inout Set<SuggestionID>,
        unlocatedFindings: inout [SemanticFinding],
        skippedLineIndices: inout Set<Int>,
        continuation: AsyncThrowingStream<RedactionEvent, Error>.Continuation
    ) async {
        let resolvedPrompt = SemanticPromptBuilder.build(
            preset: request.preset,
            customDirective: request.customDirective
        )
        let allowsKeepOverride = SemanticDecisionInput.detectsExplicitKeepDirective(in: resolvedPrompt)
        let decisionsConfig = request.config.decisionsAPI
        let thresholdPolicy = DecisionThresholdPolicy(
            autoRedactThreshold: decisionsConfig?.autoRedactThreshold ?? 0.65,
            candidateSuggestionThreshold: decisionsConfig?.candidateSuggestionThreshold ?? 0.35
        )

        // 懒加载本机预脱敏 SoM 标注图（仅当目标决策引擎需要图像时触发，且严格经过高敏纯黑强校验）。
        let gate = preRedactionGate
        let requestImage = request.image
        let maskedSceneText = StructuredPromptSerializer.serialize(sceneGraph: sceneGraph)
        let somImageProvider: @Sendable () -> PreRedactedSoMImage? = {
            do {
                return try gate.preparePreRedactedSoMImage(
                    from: requestImage,
                    cropRect: clipRect,
                    sceneGraph: sceneGraph,
                    highSensitivityRects: highSensitivityRects,
                    maskedSceneText: maskedSceneText,
                    sensitiveOriginals: sensitiveOriginals
                )
            } catch {
                MosaLog.redaction.error("pre-redaction gate blocked SoM image generation: \(error.localizedDescription)")
                return nil
            }
        }

        let decisionInput = SemanticDecisionInput(
            sceneGraph: sceneGraph,
            prompt: resolvedPrompt,
            allowsExplicitKeepOverride: allowsKeepOverride,
            thresholdPolicy: thresholdPolicy,
            somImageProvider: somImageProvider,
            enginePreference: request.config.aiEnginePreference,
            openAIConfig: request.config.openAICompatible,
            embeddedModelConfig: request.config.embeddedModel,
            decisionsAPIConfig: decisionsConfig
        )

        // 路径 1：直接注入的 `SemanticDecisionEngine`
        if let directDecisionEngine {
            let status = await directDecisionEngine.detailedAvailability()
            if case let .unavailable(reason) = status {
                continuation.yield(.degraded(reason))
                return
            }
            await executeDecisionEngine(
                activeDecisionEngine: directDecisionEngine,
                decisionInput: decisionInput,
                ocrLines: ocrLines,
                request: request,
                clipRect: clipRect,
                emittedIDs: &emittedIDs,
                skippedLineIndices: &skippedLineIndices,
                continuation: continuation
            )
            return
        }

        guard let engine = semanticEngine else { return }

        // 路径 2：统一路由器（支持显式 `.decisionsAPI` 以及已升级的本地决策引擎，未升级的旧引擎平滑回退旧路径）
        if let router = engine as? SemanticEngineRouter {
            if request.config.aiEnginePreference == .decisionsAPI {
                switch await router.resolveDecisionEngine(for: decisionInput) {
                case let .resolved(resolvedDecision):
                    await executeDecisionEngine(
                        activeDecisionEngine: resolvedDecision,
                        decisionInput: decisionInput,
                        ocrLines: ocrLines,
                        request: request,
                        clipRect: clipRect,
                        emittedIDs: &emittedIDs,
                        skippedLineIndices: &skippedLineIndices,
                        continuation: continuation
                    )
                case let .unavailable(reason):
                    continuation.yield(.degraded(reason))
                }
                return
            }

            let legacyProbe = SemanticInput(
                lines: [],
                prompt: resolvedPrompt,
                enginePreference: request.config.aiEnginePreference,
                openAIConfig: request.config.openAICompatible,
                embeddedModelConfig: request.config.embeddedModel
            )
            switch await router.resolveEngine(for: legacyProbe) {
            case let .resolved(resolvedEngine):
                if let decisionEngine = resolvedEngine as? any SemanticDecisionEngine {
                    await executeDecisionEngine(
                        activeDecisionEngine: decisionEngine,
                        decisionInput: decisionInput,
                        ocrLines: ocrLines,
                        request: request,
                        clipRect: clipRect,
                        emittedIDs: &emittedIDs,
                        skippedLineIndices: &skippedLineIndices,
                        continuation: continuation
                    )
                } else {
                    await executeLegacySemanticEngine(
                        activeEngine: resolvedEngine,
                        ocrLines: ocrLines,
                        highSensitivityMatches: highSensitivityMatches,
                        resolvedPrompt: resolvedPrompt,
                        request: request,
                        clipRect: clipRect,
                        emittedIDs: &emittedIDs,
                        unlocatedFindings: &unlocatedFindings,
                        skippedLineIndices: &skippedLineIndices,
                        continuation: continuation
                    )
                }
            case let .unavailable(reason):
                continuation.yield(.degraded(reason))
            }
            return
        }

        // 路径 3：外部直接注入的引擎若实现了 `SemanticDecisionEngine` 走新路径，否则平滑回退旧路径。
        if let decisionEngine = engine as? any SemanticDecisionEngine {
            let status = await decisionEngine.detailedAvailability()
            if case let .unavailable(reason) = status {
                continuation.yield(.degraded(reason))
                return
            }
            await executeDecisionEngine(
                activeDecisionEngine: decisionEngine,
                decisionInput: decisionInput,
                ocrLines: ocrLines,
                request: request,
                clipRect: clipRect,
                emittedIDs: &emittedIDs,
                skippedLineIndices: &skippedLineIndices,
                continuation: continuation
            )
            return
        }

        // 兼容旧版自定义 `SemanticRedactionEngine` / `ReportingSemanticRedactionEngine` 实现。
        if let reportingEngine = engine as? any ReportingSemanticRedactionEngine {
            let status = await reportingEngine.detailedAvailability()
            if case let .unavailable(reason) = status {
                continuation.yield(.degraded(reason))
                return
            }
        } else {
            let status = await engine.availability()
            if case let .unavailable(reason) = status {
                continuation.yield(.degraded(.aiUnavailable(message: reason)))
                return
            }
        }

        await executeLegacySemanticEngine(
            activeEngine: engine,
            ocrLines: ocrLines,
            highSensitivityMatches: highSensitivityMatches,
            resolvedPrompt: resolvedPrompt,
            request: request,
            clipRect: clipRect,
            emittedIDs: &emittedIDs,
            unlocatedFindings: &unlocatedFindings,
            skippedLineIndices: &skippedLineIndices,
            continuation: continuation
        )
    }

    private func executeDecisionEngine(
        activeDecisionEngine: any SemanticDecisionEngine,
        decisionInput: SemanticDecisionInput,
        ocrLines: [OCRLine],
        request: RedactionRequest,
        clipRect: PixelRect,
        emittedIDs: inout Set<SuggestionID>,
        skippedLineIndices: inout Set<Int>,
        continuation: AsyncThrowingStream<RedactionEvent, Error>.Continuation
    ) async {
        guard !decisionInput.sceneGraph.candidatesByID.isEmpty else {
            MosaLog.redaction.debug("skipped semantic decision inference: scene graph has no candidate nodes")
            return
        }

        var emittedSemanticIDs: Set<SuggestionID> = []
        let hasCustomDirective = decisionInput.prompt.customDirective != nil

        do {
            for try await event in activeDecisionEngine.decide(decisionInput) {
                if Task.isCancelled { return }
                switch event {
                case let .decisions(batch):
                    guard !batch.isEmpty else { continue }
                    let resolved = NodeDecisionResolver.resolve(
                        decisions: batch,
                        in: decisionInput.sceneGraph,
                        ocrLines: ocrLines,
                        engineID: activeDecisionEngine.id,
                        config: request.config,
                        thresholdPolicy: decisionInput.thresholdPolicy,
                        allowsExplicitKeepOverride: decisionInput.allowsExplicitKeepOverride,
                        hasCustomDirective: hasCustomDirective,
                        clipRect: clipRect
                    )
                    let fresh = resolved.suggestions.filter { emittedSemanticIDs.insert($0.id).inserted }
                    if !fresh.isEmpty {
                        for item in fresh {
                            emittedIDs.insert(item.id)
                        }
                        continuation.yield(.suggestions(fresh, stage: .semantic))
                    }

                case let .skippedNodeIDs(nodeIDs, reason):
                    let mappedLines = Set(nodeIDs.compactMap { decisionInput.sceneGraph.candidatesByID[$0]?.lineIndex })
                    if !mappedLines.isEmpty {
                        skippedLineIndices.formUnion(mappedLines)
                        continuation.yield(.skippedLines(indices: mappedLines.sorted(), reason: reason))
                    }

                case let .degraded(reason):
                    continuation.yield(.degraded(reason))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            MosaLog.redaction.error("semantic decision stage degraded with error: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: error.localizedDescription)))
        }
    }

    private func executeLegacySemanticEngine(
        activeEngine: any SemanticRedactionEngine,
        ocrLines: [OCRLine],
        highSensitivityMatches: [RuleMatch],
        resolvedPrompt: ResolvedPrompt,
        request: RedactionRequest,
        clipRect: PixelRect,
        emittedIDs: inout Set<SuggestionID>,
        unlocatedFindings: inout [SemanticFinding],
        skippedLineIndices: inout Set<Int>,
        continuation: AsyncThrowingStream<RedactionEvent, Error>.Continuation
    ) async {
        let preprocessed = PlaceholderPreprocessor.preprocess(
            ocrLines: ocrLines,
            ruleMatches: highSensitivityMatches
        )
        let filteredLines = SemanticLineFilter.filter(
            preprocessed.lines,
            hasCustomDirective: resolvedPrompt.customDirective != nil
        )
        guard !filteredLines.isEmpty else {
            MosaLog.redaction.debug("skipped semantic inference: no lines remained after noise filtering")
            return
        }

        let semanticInput = SemanticInput(
            lines: filteredLines,
            prompt: resolvedPrompt,
            enginePreference: request.config.aiEnginePreference,
            openAIConfig: request.config.openAICompatible,
            embeddedModelConfig: request.config.embeddedModel
        )

        var emittedSemanticIDs: Set<SuggestionID> = []

        func handleFindingsBatch(_ batch: [SemanticFinding]) {
            guard !batch.isEmpty else { return }
            let locatedBatch = RedactionLocator.locate(findings: batch, in: ocrLines)
            if !locatedBatch.unlocated.isEmpty {
                unlocatedFindings.append(contentsOf: locatedBatch.unlocated)
            }
            guard !locatedBatch.located.isEmpty else { return }

            let merged = RedactionMerger.mergeSemanticResults(
                locatedBatch.located,
                engineID: activeEngine.id,
                config: request.config,
                clipRect: clipRect
            )
            // 过滤与本轮已推送语义建议重叠/重复的 ID（来自相邻块 1 行重叠去重）。
            let fresh = merged.filter { emittedSemanticIDs.insert($0.id).inserted }
            if !fresh.isEmpty {
                for item in fresh {
                    emittedIDs.insert(item.id)
                }
                continuation.yield(.suggestions(fresh, stage: .semantic))
            }
        }

        do {
            if let reportingEngine = activeEngine as? any ReportingSemanticRedactionEngine {
                for try await event in reportingEngine.analyzeWithEvents(semanticInput) {
                    if Task.isCancelled { return }
                    switch event {
                    case let .findings(batch):
                        handleFindingsBatch(batch)
                    case let .skippedLines(indices, reason):
                        skippedLineIndices.formUnion(indices)
                        continuation.yield(.skippedLines(indices: indices, reason: reason))
                    case let .degraded(reason):
                        continuation.yield(.degraded(reason))
                    }
                }
            } else {
                for try await batch in activeEngine.analyze(semanticInput) {
                    if Task.isCancelled { return }
                    handleFindingsBatch(batch)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            MosaLog.redaction.error("semantic stage degraded with error: \(error.localizedDescription)")
            continuation.yield(.degraded(.semanticError(message: error.localizedDescription)))
        }
    }

    // MARK: - OCR 缓存管理

    private func readCache(for key: OCRCacheKey) -> CachedDocumentState? {
        cache[key]
    }

    private func writeCache(_ value: CachedDocumentState, for key: OCRCacheKey) {
        cache[key] = value
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        while cacheOrder.count > maxCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}
