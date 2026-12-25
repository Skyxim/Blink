import CoreGraphics
import Foundation
import BlinkCore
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
        /// OCR/快速通道缓存必须随检测开关和规则配置失效，避免重跑复用旧配置结果。
        let configFingerprint: Int

        init(documentID: UUID, cropRect: PixelRect, config: RedactionConfig) {
            self.documentID = documentID
            cropX = Int(cropRect.rect.minX.rounded())
            cropY = Int(cropRect.rect.minY.rounded())
            cropWidth = Int(cropRect.rect.width.rounded())
            cropHeight = Int(cropRect.rect.height.rounded())
            languages = config.ocrLanguages
            configFingerprint = Self.fingerprint(config)
        }

        private static func fingerprint(_ config: RedactionConfig) -> Int {
            var hasher = Hasher()
            hasher.combine(config.detectFaces)
            hasher.combine(config.detectBarcodes)
            hasher.combine(config.detectPhones)
            hasher.combine(config.detectEmails)
            hasher.combine(config.detectIDNumbers)
            hasher.combine(config.detectPersonNames)
            hasher.combine(config.detectAddresses)
            hasher.combine(config.detectOrganizations)
            hasher.combine(config.detectBankCards)
            hasher.combine(config.detectFinancialAmounts)
            hasher.combine(config.detectLicensePlates)
            hasher.combine(config.detectPublicIPAddresses)
            hasher.combine(config.detectPrivateIPAddresses)
            hasher.combine(config.detectMACAddresses)
            hasher.combine(config.detectURLs)
            hasher.combine(config.detectCredentials)
            hasher.combine(config.customKeywords)
            hasher.combine(config.customRegexPatterns)
            hasher.combine(config.enableNaturalLanguageNER)
            hasher.combine(config.enableIPByDefault)
            hasher.combine(config.defaultTextRedactionStyle)
            hasher.combine(config.unifyRedactionStyle)
            return hasher.finalize()
        }
    }

    private struct CachedDocumentState: Sendable {
        let ocrResult: OCRResult
        let visualDetections: [VisualDetection]
        /// 一次构建永久复用的纯文本空间关系图（零内容分析）。
        let textGraph: ScreenTextGraph
        let highSensitivityMatches: [RuleMatch]
        let sceneGraph: ScreenSceneGraph
        let highSensitivityRects: [PixelRect]
        let sensitiveOriginals: [String]
        /// 阶段一快速通道产出的建议映射（供 AI `keep` 纠偏 Tier B 误报时覆写关闭）。
        let fastSuggestionsByID: [SuggestionID: RedactionSuggestion]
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

    /// 查询当前是否已为指定 `(documentID, cropRect, languages)` 缓存了 `ScreenTextGraph`。
    public func cachedTextGraph(
        documentID: UUID,
        cropRect: PixelRect,
        languages: [String]
    ) -> ScreenTextGraph? {
        cache.first { key, _ in
            key.documentID == documentID
                && key.languages == languages
                && key.cropX == Int(cropRect.rect.minX.rounded())
                && key.cropY == Int(cropRect.rect.minY.rounded())
                && key.cropWidth == Int(cropRect.rect.width.rounded())
                && key.cropHeight == Int(cropRect.rect.height.rounded())
        }?.value.textGraph
    }

    /// 查询当前是否已为指定 `(documentID, cropRect, languages)` 缓存了 `ScreenSceneGraph`（便于诊断与单测验证）。
    public func cachedSceneGraph(
        documentID: UUID,
        cropRect: PixelRect,
        languages: [String]
    ) -> ScreenSceneGraph? {
        cache.first { key, _ in
            key.documentID == documentID
                && key.languages == languages
                && key.cropX == Int(cropRect.rect.minX.rounded())
                && key.cropY == Int(cropRect.rect.minY.rounded())
                && key.cropWidth == Int(cropRect.rect.width.rounded())
                && key.cropHeight == Int(cropRect.rect.height.rounded())
        }?.value.sceneGraph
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

    /// 结构化 OCR 接口：返回完整识别行与按块选择所需的几何信息。
    public nonisolated func recognize(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String] = ["zh-Hans", "zh-Hant", "en-US"],
        usesLanguageCorrection: Bool = true
    ) async throws -> OCRResult {
        try await ocrService.recognize(
            in: image,
            cropRect: cropRect,
            languages: languages,
            usesLanguageCorrection: usesLanguageCorrection
        )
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
            config: request.config
        )

        var ocrResult = OCRResult(imageSize: fullSize, lines: [])
        var cachedVisualDetections: [VisualDetection] = []
        var textGraph: ScreenTextGraph?
        var ruleProjection: RuleProjectionResult?
        var ruleMatchesForPlaceholder: [RuleMatch] = []
        var sceneGraph: ScreenSceneGraph?
        var highSensitivityRects: [PixelRect] = []
        var sensitiveOriginals: [String] = []
        var fastSuggestionsByID: [SuggestionID: RedactionSuggestion] = [:]
        var totalSuggestionIDs: Set<SuggestionID> = []
        var unlocatedFindings: [SemanticFinding] = []
        var skippedLineIndices: Set<Int> = []

        // 阶段一：OCR、纯空间关系图构建与内容分析规则投影（`skipFastChannel = true` 且缓存命中时直接复用纯图与 OCR，零重新建图开销）。
        if request.skipFastChannel, let cached = readCache(for: cacheKey) {
            ocrResult = cached.ocrResult
            cachedVisualDetections = cached.visualDetections
            textGraph = cached.textGraph
            ruleMatchesForPlaceholder = cached.highSensitivityMatches
            sceneGraph = cached.sceneGraph
            highSensitivityRects = cached.highSensitivityRects
            sensitiveOriginals = cached.sensitiveOriginals
            fastSuggestionsByID = cached.fastSuggestionsByID
            // 在复用的纯图上仅按当前配置轻量重跑规则投影，无需重建图。
            ruleProjection = RuleProjection.analyze(
                graph: cached.textGraph,
                ocrLines: cached.ocrResult.lines,
                config: request.config,
                ruleEngine: ruleEngine
            )
            continuation.yield(.ocrCompleted(ocrResult))
            BlinkLog.redaction.debug("reused cached ocr and text graph for document \(request.documentID.uuidString)")
        } else {
            let ocrServiceRef = ocrService
            let visualDetectorRef = visualDetector

            // 并行执行视觉检测（除非跳过快速通道）与 Vision OCR。
            async let visualOutcome: Result<[VisualDetection], Error> = request.skipFastChannel
                ? .success([])
                : {
                    do {
                        return .success(try await visualDetectorRef.detect(
                            in: request.image,
                            cropRect: effectiveCropRect,
                            config: request.config
                        ))
                    } catch {
                        return .failure(error)
                    }
                }()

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

            let resolvedVisualOutcome = await visualOutcome
            let ocrOutcome = await ocrTask
            let visualDetections: [VisualDetection]
            switch resolvedVisualOutcome {
            case let .success(detections):
                visualDetections = detections
            case let .failure(error):
                if error is CancellationError { return }
                BlinkLog.redaction.error("visual detector failed: \(error.localizedDescription)")
                continuation.yield(.degraded(.semanticError(message: "视觉敏感项检测失败：\(error.localizedDescription)；人脸、头像与二维码可能漏打码，请人工检查")))
                visualDetections = []
            }
            cachedVisualDetections = visualDetections

            if Task.isCancelled { return }

            switch ocrOutcome {
            case let .success(result):
                ocrResult = result
                continuation.yield(.ocrCompleted(result))
            case let .failure(error):
                if error is CancellationError { return }
                BlinkLog.redaction.error("ocr failed: \(error.localizedDescription)")
                continuation.yield(.degraded(.ocrFailed(message: error.localizedDescription)))
            }

            // 1. 构建底层纯文本空间关系图（零内容分析，一次构建永久缓存）。
            let builtTextGraph = ScreenTextGraphBuilder.build(
                ocrLines: ocrResult.lines,
                visualDetections: visualDetections,
                image: request.image,
                imageSize: fullSize,
                cropRect: effectiveCropRect
            )
            textGraph = builtTextGraph

            // 2. 上层 A：在纯图之上执行内容分析与三档规则投影（含锚定词表、地理三级、公共/开发实体过滤与 LabelGuard）。
            let builtRuleProjection = RuleProjection.analyze(
                graph: builtTextGraph,
                ocrLines: ocrResult.lines,
                config: request.config,
                ruleEngine: ruleEngine
            )
            ruleProjection = builtRuleProjection
            for invalidRegex in builtRuleProjection.invalidCustomRegexes {
                continuation.yield(.degraded(.customRegexInvalid(pattern: invalidRegex.pattern)))
            }

            ruleMatchesForPlaceholder = builtRuleProjection.tierAMatches

            // 保留兼容 `ScreenSceneGraph` 供 SoM 门禁与遗留自定义引擎使用。
            let builtSceneGraph = ScreenLayoutAnalyzer.analyze(
                ocrLines: ocrResult.lines,
                visualDetections: visualDetections,
                highSensitivityMatches: builtRuleProjection.tierAMatches,
                fastRuleMatches: builtRuleProjection.fastRuleMatches,
                imageSize: fullSize,
                cropRect: effectiveCropRect,
                hasCustomDirective: request.customDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            )
            sceneGraph = builtSceneGraph

            let linesByIndex = Dictionary(uniqueKeysWithValues: ocrResult.lines.map { ($0.index, $0) })
            highSensitivityRects = ruleMatchesForPlaceholder.flatMap { match in
                match.spans.flatMap { span -> [PixelRect] in
                    guard let line = linesByIndex[span.lineIndex] else { return [] }
                    return line.pixelRects(for: span.range).filter { !$0.isEmpty }
                }
            }
            sensitiveOriginals = ruleMatchesForPlaceholder.map(\.matchedText)

            var emittedFastSuggestions: [RedactionSuggestion] = []
            if !request.skipFastChannel {
                var fastSuggestions = RedactionMerger.mergeFastChannel(
                    visualDetections: visualDetections,
                    ruleMatches: builtRuleProjection.fastRuleMatches,
                    ocrLines: ocrResult.lines,
                    clipRect: effectiveCropRect
                )

                // 对快速通道高置信确认的人名/机构执行同屏实体一致性传播（经 LabelGuard 保护）。
                let fastSeeds: [EntityPropagationPass.ConfirmedEntity] = builtRuleProjection.fastRuleMatches.compactMap { match in
                    guard match.isEnabled,
                          match.category == .personName || match.category == .organization
                    else {
                        return nil
                    }
                    return EntityPropagationPass.ConfirmedEntity(text: match.matchedText, category: match.category)
                }
                let propagatedFast = EntityPropagationPass.propagate(
                    seeds: fastSeeds,
                    graph: builtTextGraph,
                    ruleResult: builtRuleProjection,
                    ocrLines: ocrResult.lines,
                    existingSuggestionIDs: Set(fastSuggestions.map(\.id)),
                    config: request.config,
                    source: .rule(ruleID: "propagation.fast"),
                    clipRect: effectiveCropRect
                )
                fastSuggestions.append(contentsOf: propagatedFast)
                emittedFastSuggestions = fastSuggestions

                for suggestion in fastSuggestions {
                    totalSuggestionIDs.insert(suggestion.id)
                    fastSuggestionsByID[suggestion.id] = suggestion
                }
                if !fastSuggestions.isEmpty {
                    continuation.yield(.suggestions(fastSuggestions, stage: .fast))
                }
            }

            writeCache(
                CachedDocumentState(
                    ocrResult: ocrResult,
                    visualDetections: visualDetections,
                    textGraph: builtTextGraph,
                    highSensitivityMatches: ruleMatchesForPlaceholder,
                    sceneGraph: builtSceneGraph,
                    highSensitivityRects: highSensitivityRects,
                    sensitiveOriginals: sensitiveOriginals,
                    fastSuggestionsByID: Dictionary(uniqueKeysWithValues: emittedFastSuggestions.map { ($0.id, $0) })
                ),
                for: cacheKey
            )
        }

        if Task.isCancelled { return }

        // 阶段二：语义决策通道（优先走新架构 `AIProjection` + 分组 JSON + `DecisionVerifier` + 同屏传播）。
        let hasSemanticTarget = directDecisionEngine != nil || semanticEngine != nil
        if request.config.enableSemanticAI,
           hasSemanticTarget,
           let activeSceneGraph = sceneGraph,
           !ocrResult.lines.isEmpty || !activeSceneGraph.candidatesByID.isEmpty || !(textGraph?.nodes.isEmpty ?? true)
        {
            await runSemanticStage(
                sceneGraph: activeSceneGraph,
                textGraph: textGraph,
                ruleProjection: ruleProjection,
                visualDetections: cachedVisualDetections,
                fastSuggestionsByID: fastSuggestionsByID,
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

    private func runSemanticStage(
        sceneGraph: ScreenSceneGraph,
        textGraph: ScreenTextGraph?,
        ruleProjection: RuleProjectionResult?,
        visualDetections: [VisualDetection],
        fastSuggestionsByID: [SuggestionID: RedactionSuggestion],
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

        // 基于纯空间关系图构建双密度关系还原文本投影（云端 compact 档 + 端侧小模型 rich 档）。
        // 仅当快速通道实际产出且启用了对应建议 ID 时才标记 `[#n*]`，避免跳过快速通道时 AI 误以为已预选而漏打。
        let activeFastIDs = Set(fastSuggestionsByID.values.filter(\.isEnabled).map(\.id))
        let compactAIProjection: AIProjection?
        let richAIProjection: AIProjection?
        if let textGraph, let ruleProjection {
            compactAIProjection = AIProjection.build(
                graph: textGraph,
                ruleResult: ruleProjection,
                ocrLines: ocrLines,
                visualDetections: visualDetections,
                density: .compact,
                activeFastSuggestionIDs: activeFastIDs,
                includeRawFallbackWhenIncomplete: true
            )
            richAIProjection = AIProjection.build(
                graph: textGraph,
                ruleResult: ruleProjection,
                ocrLines: ocrLines,
                visualDetections: visualDetections,
                density: .rich,
                activeFastSuggestionIDs: activeFastIDs,
                includeRawFallbackWhenIncomplete: true
            )
        } else {
            compactAIProjection = nil
            richAIProjection = nil
        }

        // 懒加载本机预脱敏 SoM 标注图（仅当目标决策引擎需要图像时触发，且严格经过高敏纯黑强校验）。
        let gate = preRedactionGate
        let requestImage = request.image
        let maskedSceneText = compactAIProjection?.renderedText ?? StructuredPromptSerializer.serialize(sceneGraph: sceneGraph)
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
                BlinkLog.redaction.error("pre-redaction gate blocked SoM image generation: \(error.localizedDescription)")
                return nil
            }
        }

        let decisionInput = SemanticDecisionInput(
            sceneGraph: sceneGraph,
            textGraph: textGraph,
            ruleProjection: ruleProjection,
            aiProjection: compactAIProjection,
            richAIProjection: richAIProjection,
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
                fastSuggestionsByID: fastSuggestionsByID,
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
                        fastSuggestionsByID: fastSuggestionsByID,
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
                        fastSuggestionsByID: fastSuggestionsByID,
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
                fastSuggestionsByID: fastSuggestionsByID,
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
        fastSuggestionsByID: [SuggestionID: RedactionSuggestion],
        ocrLines: [OCRLine],
        request: RedactionRequest,
        clipRect: PixelRect,
        emittedIDs: inout Set<SuggestionID>,
        skippedLineIndices: inout Set<Int>,
        continuation: AsyncThrowingStream<RedactionEvent, Error>.Continuation
    ) async {
        let hasProjectionContent = decisionInput.aiProjection?.hasDecisionContent ?? false
        guard hasProjectionContent || !decisionInput.sceneGraph.candidatesByID.isEmpty else {
            BlinkLog.redaction.debug("skipped semantic decision inference: graph has no candidate slots")
            return
        }

        var emittedSemanticIDs: Set<SuggestionID> = []
        var enabledSemanticArea: CGFloat = 0
        var areaCircuitOpen = false
        let hasCustomDirective = decisionInput.prompt.customDirective != nil

        do {
            for try await event in activeDecisionEngine.decide(decisionInput) {
                if Task.isCancelled { return }
                switch event {
                case let .envelope(envelope):
                    guard let textGraph = decisionInput.textGraph,
                          let ruleProjection = decisionInput.ruleProjection,
                          let projection = decisionInput.aiProjection ?? decisionInput.richAIProjection
                    else {
                        continue
                    }

                    let fastEnabledArea = NodeDecisionResolver.computeEnabledArea(
                        in: fastSuggestionsByID.values.filter(\.isEnabled)
                    )
                    let verified = DecisionVerifier.verify(
                        envelope: envelope,
                        projection: projection,
                        graph: textGraph,
                        ruleResult: ruleProjection,
                        ocrLines: ocrLines,
                        engineID: activeDecisionEngine.id,
                        config: request.config,
                        thresholdPolicy: decisionInput.thresholdPolicy,
                        allowsExplicitKeepOverride: decisionInput.allowsExplicitKeepOverride,
                        customDirective: decisionInput.prompt.customDirective,
                        clipRect: clipRect,
                        existingEnabledArea: fastEnabledArea + enabledSemanticArea,
                        forceAreaProtected: areaCircuitOpen
                    )
                    areaCircuitOpen = areaCircuitOpen || verified.areaCircuitBreakerTriggered
                    enabledSemanticArea += DecisionVerifier.computeEnabledArea(in: verified.suggestions)
                    var outgoingBatch: [RedactionSuggestion] = []

                    // 1. 输出新校验通过的 AI 建议。
                    for item in verified.suggestions where emittedSemanticIDs.insert(item.id).inserted {
                        emittedIDs.insert(item.id)
                        outgoingBatch.append(item)
                    }

                    // 2. 将 AI 通过 `keep` 纠偏取消的 Tier B 快速通道误报覆写为 `isEnabled: false`。
                    for cancelledID in verified.cancelledFastSuggestionIDs {
                        if let original = fastSuggestionsByID[cancelledID],
                           emittedSemanticIDs.insert(cancelledID).inserted
                        {
                            outgoingBatch.append(
                                RedactionSuggestion(
                                    id: original.id,
                                    regions: original.regions,
                                    category: original.category,
                                    source: .semantic(engineID: activeDecisionEngine.id.rawValue),
                                    style: original.style,
                                    reason: "AI 语境纠偏·已保留",
                                    isEnabled: false
                                )
                            )
                        }
                    }

                    // 3. 对 AI 确认的高置信人名/机构执行同屏实体一致性传播（经 LabelGuard 保护）。
                    var propagationSeeds: [EntityPropagationPass.ConfirmedEntity] = []
                    for hit in envelope.slotHits where hit.category == .personName || hit.category == .organization {
                        if let lineIndex = AIInputCompletenessValidator.lineIndex(forRawLineID: hit.slotID),
                           projection.rawFallbackLineIndices.contains(lineIndex),
                           let line = ocrLines.first(where: { $0.index == lineIndex })
                        {
                            propagationSeeds.append(.init(text: line.text, category: hit.category))
                        } else if let slot = projection.slotsByID[hit.slotID],
                           let text = slot.stitchedSpan?.logicalText
                        {
                            propagationSeeds.append(.init(text: text, category: hit.category))
                        }
                    }
                    for spanHit in envelope.spanHits where spanHit.category == .personName || spanHit.category == .organization {
                        propagationSeeds.append(.init(text: spanHit.text, category: spanHit.category))
                    }
                    let propagated = EntityPropagationPass.propagate(
                        seeds: propagationSeeds,
                        graph: textGraph,
                        ruleResult: ruleProjection,
                        ocrLines: ocrLines,
                        existingSuggestionIDs: emittedIDs.union(emittedSemanticIDs),
                        config: request.config,
                        source: .semantic(engineID: activeDecisionEngine.id.rawValue),
                        clipRect: clipRect
                    )
                    for item in propagated where emittedSemanticIDs.insert(item.id).inserted {
                        emittedIDs.insert(item.id)
                        outgoingBatch.append(item)
                    }

                    if !outgoingBatch.isEmpty {
                        continuation.yield(.suggestions(outgoingBatch, stage: .semantic))
                    }

                case let .decisions(batch):
                    guard !batch.isEmpty else { continue }
                    let fastEnabledArea = NodeDecisionResolver.computeEnabledArea(
                        in: fastSuggestionsByID.values.filter(\.isEnabled)
                    )
                    let resolved = NodeDecisionResolver.resolve(
                        decisions: batch,
                        in: decisionInput.sceneGraph,
                        ocrLines: ocrLines,
                        engineID: activeDecisionEngine.id,
                        config: request.config,
                        thresholdPolicy: decisionInput.thresholdPolicy,
                        allowsExplicitKeepOverride: decisionInput.allowsExplicitKeepOverride,
                        hasCustomDirective: hasCustomDirective,
                        clipRect: clipRect,
                        existingEnabledArea: fastEnabledArea + enabledSemanticArea,
                        forceAreaProtected: areaCircuitOpen
                    )
                    areaCircuitOpen = areaCircuitOpen || resolved.areaCircuitBreakerTriggered
                    enabledSemanticArea += NodeDecisionResolver.computeEnabledArea(in: resolved.suggestions)
                    if !resolved.discardedNodeIDs.isEmpty {
                        continuation.yield(.degraded(.semanticError(message: "AI 返回了 \(resolved.discardedNodeIDs.count) 个无法定位的节点 ID，已忽略，请人工检查")))
                    }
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
            BlinkLog.redaction.error("semantic decision stage degraded with error: \(error.localizedDescription)")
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
            BlinkLog.redaction.debug("skipped semantic inference: no lines remained after noise filtering")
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
            BlinkLog.redaction.error("semantic stage degraded with error: \(error.localizedDescription)")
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
