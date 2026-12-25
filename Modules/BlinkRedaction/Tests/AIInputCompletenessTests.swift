import CoreGraphics
import Foundation
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("OCR 召回与 AI 输入完整性测试", .timeLimit(.minutes(1)))
struct AIInputCompletenessTests {
    private let fullSize = CGSize(width: 5120, height: 2880)
    private let clipRect = PixelRect(x: 0, y: 0, width: 5120, height: 2880)

    /// 模拟聚类遗漏：节点仍在图中，但未进入任何渲染区块。
    private func graphExcludingLineFromClusters(
        _ lineIndex: Int,
        graph: ScreenTextGraph
    ) -> ScreenTextGraph {
        let excludedNodeIDs = Set(
            graph.nodes.values.compactMap { node in
                node.textFragment?.lineIndex == lineIndex ? node.id : nil
            }
        )
        let clusters = graph.clusters.compactMap { cluster -> GraphCluster? in
            let nodeIDs = cluster.nodeIDs.filter { !excludedNodeIDs.contains($0) }
            guard !nodeIDs.isEmpty else { return nil }
            return GraphCluster(id: cluster.id, nodeIDs: nodeIDs, bounds: cluster.bounds)
        }
        return ScreenTextGraph(
            imageSize: graph.imageSize,
            cropRect: graph.cropRect,
            nodes: graph.nodes,
            orderedNodeIDs: graph.orderedNodeIDs,
            outgoingEdges: graph.outgoingEdges,
            incomingEdges: graph.incomingEdges,
            clusters: clusters,
            clusterByNodeID: graph.clusterByNodeID,
            visualRowByNodeID: graph.visualRowByNodeID,
            medianLineHeight: graph.medianLineHeight
        )
    }

    @Test("5K 全屏截图最小字高阈值显著低于 Vision 默认 3.1%")
    func ocrMinimumTextHeightForLargeScreens() {
        let fraction = VisionOCRService.minimumTextHeightFraction(for: 2880)
        #expect(fraction < 0.03125)
        #expect(fraction * 2880 >= 7.9)
        #expect(fraction * 2880 <= 8.1)
    }

    @Test("OCR 结果按识别行生成可独立选择的块并保持阅读顺序")
    func ocrResultBuildsSelectableBlocks() {
        let lines = [
            OCRLine(
                index: 0,
                text: "白行",
                bounds: PixelRect(x: 18, y: 42, width: 30, height: 12)
            ),
            OCRLine(
                index: 1,
                text: "江宇玲",
                bounds: PixelRect(x: 18, y: 64, width: 42, height: 14)
            ),
        ]
        let result = OCRResult(imageSize: CGSize(width: 636, height: 526), lines: lines)

        #expect(result.blocks.count == 2)
        #expect(result.blocks.map(\.id) == [0, 1])
        #expect(result.blocks.map(\.index) == [0, 1])
        #expect(result.blocks.map(\.text) == ["白行", "江宇玲"])
        #expect(result.blocks.map(\.lineIndices) == [[0], [1]])
        #expect(result.blocks.map(\.bounds) == lines.map(\.bounds))
        #expect(result.plainText == "白行\n江宇玲")
    }

    @Test("空 OCR 结果不生成可选块")
    func emptyOCRResultHasNoBlocks() {
        let result = OCRResult(imageSize: fullSize, lines: [])
        #expect(result.blocks.isEmpty)
        #expect(result.plainText.isEmpty)
    }

    @Test("遗漏 OCR 行使用保留编号，不占用普通槽位号且不重复已渲染行")
    func omittedOCRLinesUseReservedIDs() {
        let lines = [
            OCRLine(index: 0, text: "姓名: 张三", bounds: PixelRect(x: 40, y: 60, width: 200, height: 20)),
            OCRLine(index: 1, text: "订单编号: A1024", bounds: PixelRect(x: 40, y: 92, width: 220, height: 20)),
            OCRLine(index: 2, text: "孤立页脚文字", bounds: PixelRect(x: 40, y: 124, width: 200, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let partiallyClusteredGraph = graphExcludingLineFromClusters(2, graph: graph)

        let reservedID = AIInputCompletenessValidator.rawLineID(for: 2)
        #expect(reservedID >= 100_000)
        #expect(!ruleResult.protectedLabelIndex.protectedRangesByLine.isEmpty)

        let projection = AIProjection.build(
            graph: partiallyClusteredGraph,
            ruleResult: ruleResult,
            ocrLines: lines,
            visualDetections: []
        )
        let raw = AIInputCompletenessValidator.rawLinesText(lineIndices: [2], ocrLines: lines)
        #expect(raw.contains("[#\(reservedID)] 孤立页脚文字"))
        #expect(raw.contains("订单编号") == false)
        #expect(AIInputCompletenessValidator.lineIndex(forRawLineID: reservedID) == 2)
        #expect(AIInputCompletenessValidator.lineIndex(forRawLineID: 1) == nil)
        #expect(projection.rawFallbackLineIndices.contains(2))
        #expect(projection.rawFallbackText?.contains("[#\(reservedID)] 孤立页脚文字") == true)
        #expect(!projection.rawFallbackLineIndices.contains(1))
    }

    @Test("Tier A 已遮罩行绝不作为原始后备行再次发送给 AI")
    func tierARedactedLinesNeverEnterRawFallback() {
        let lines = [
            OCRLine(
                index: 0,
                text: "OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890",
                bounds: PixelRect(x: 40, y: 60, width: 520, height: 20)
            ),
            OCRLine(
                index: 1,
                text: "订单编号: A1024",
                bounds: PixelRect(x: 40, y: 92, width: 220, height: 20)
            ),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        #expect(ruleResult.tierAMatches.contains { $0.category == .credential })

        let projection = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [])
        #expect(!projection.rawFallbackLineIndices.contains(0))
        #expect(projection.rawFallbackText?.contains("sk-proj-") != true)
        #expect(projection.renderedText.contains("⟦已遮罩·凭证⟧"))
    }

    @Test("验证器只接受当前投影真实发送过的原始行编号")
    func verifierRejectsRawLineIDsThatWereNotSent() {
        let lines = [
            OCRLine(
                index: 0,
                text: "OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890",
                bounds: PixelRect(x: 40, y: 60, width: 520, height: 20)
            ),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let projection = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [])
        let envelope = ParsedDecisionEnvelope(
            slotHits: [
                .init(slotID: AIInputCompletenessValidator.rawLineID(for: 0), category: .credential),
            ],
            parsedLayer: 1
        )

        let verified = DecisionVerifier.verify(
            envelope: envelope,
            projection: projection,
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAICompatible,
            config: .default,
            clipRect: clipRect
        )
        #expect(verified.suggestions.isEmpty)
        #expect(verified.discardedSlotIDs.contains(AIInputCompletenessValidator.rawLineID(for: 0)))
    }

    @Test("宽松文本解析支持 7 位以上原始行保留编号")
    func looseTextParserAcceptsRawLineReservedIDs() {
        let rawLineID = AIInputCompletenessValidator.rawLineID(for: 42)
        let envelope = DecisionEnvelopeParser.parse("#\(rawLineID) credential")
        #expect(envelope.slotHits.count == 1)
        #expect(envelope.slotHits.first?.slotID == rawLineID)
        #expect(envelope.slotHits.first?.category == .credential)
    }

    @Test("单块快速路径把原始后备行合并进分块行号，避免跳过统计漏行")
    func singleChunkIncludesRawFallbackLineIndices() {
        let lines = [
            OCRLine(
                index: 0,
                text: "联系人: 张三",
                bounds: PixelRect(x: 40, y: 60, width: 200, height: 20)
            ),
            OCRLine(
                index: 1,
                text: "OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890",
                bounds: PixelRect(x: 40, y: 92, width: 520, height: 20)
            ),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let projection = AIProjection.build(
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            visualDetections: []
        )
        let chunks = projection.makeChunks(maxTokensPerChunk: 4096)
        #expect(chunks.count == 1)
        #expect(
            projection.rawFallbackLineIndices.isSubset(
                of: Set(chunks[0].lineIndices)
            )
        )
    }

    @Test("遗漏原始行命中经 LabelGuard 扣除字段标签，只打码值")
    func rawLineHitUsesLabelGuard() throws {
        let lines = [
            OCRLine(index: 0, text: "姓名: 张三", bounds: PixelRect(x: 40, y: 60, width: 200, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(
            graph: graph,
            ocrLines: lines,
            config: .default
        )
        let partiallyClusteredGraph = graphExcludingLineFromClusters(0, graph: graph)
        let projection = AIProjection.build(
            graph: partiallyClusteredGraph,
            ruleResult: ruleResult,
            ocrLines: lines,
            visualDetections: []
        )
        #expect(projection.rawFallbackLineIndices.contains(0))
        let envelope = ParsedDecisionEnvelope(
            slotHits: [
                .init(
                    slotID: AIInputCompletenessValidator.rawLineID(for: 0),
                    category: .personName,
                    confidence: 0.9
                ),
            ],
            parsedLayer: 1
        )
        let verified = DecisionVerifier.verify(
            envelope: envelope,
            projection: projection,
            graph: partiallyClusteredGraph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAICompatible,
            config: .default,
            clipRect: clipRect
        )

        #expect(verified.suggestions.count == 1)
        let suggestion = try #require(verified.suggestions.first)
        #expect(suggestion.category == .personName)
        #expect(suggestion.isEnabled)
        let expectedX = lines[0].bounds.rect.minX + lines[0].bounds.rect.width * 0.4
        #expect(suggestion.regions.allSatisfy { $0.rect.minX >= expectedX - 2 })
    }

    @Test("遗漏原始行会生成 Decisions 问题、可解析回信封并经校验生成建议")
    func rawFallbackLineCanBeAnsweredByDecisionsAPI() throws {
        let lines = [
            OCRLine(
                index: 0,
                text: "安全说明：本工具仅在你有权限查看的页面中运行。",
                bounds: PixelRect(x: 40, y: 60, width: 560, height: 20)
            ),
            OCRLine(
                index: 1,
                text: "联系人：陈晓",
                bounds: PixelRect(x: 40, y: 92, width: 200, height: 20)
            ),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let partiallyClusteredGraph = graphExcludingLineFromClusters(1, graph: graph)
        let projection = AIProjection.build(
            graph: partiallyClusteredGraph,
            ruleResult: ruleResult,
            ocrLines: lines,
            visualDetections: []
        )

        let rawLineID = AIInputCompletenessValidator.rawLineID(for: 1)
        #expect(projection.rawFallbackLineIndices.contains(1))
        let questions = OpenAIDecisionsEngine.buildQuestions(from: projection)
        #expect(
            questions.contains {
                $0.id == "S\(rawLineID)"
                    && $0.type == "choice"
                    && $0.question.contains("[#\(rawLineID)]")
            }
        )

        let allExpectedIDs = projection.slotsByID.keys + [rawLineID]
        let answers = allExpectedIDs.map { id in
            if id == rawLineID {
                return "\"S\(id)\": {\"type\": \"choice\", \"choice\": \"personName\", \"confidence\": 0.93}"
            }
            return "\"S\(id)\": {\"type\": \"choice\", \"choice\": \"keep\", \"confidence\": 0.98}"
        }.joined(separator: ",\n")
        let response = """
        {
          "answers": {
            \(answers)
          }
        }
        """
        let envelope = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
            data: Data(response.utf8),
            projection: projection,
            expectedIDs: allExpectedIDs
        )
        #expect(
            envelope.slotHits.contains {
                $0.slotID == rawLineID && $0.category == .personName
            }
        )

        let verified = DecisionVerifier.verify(
            envelope: envelope,
            projection: projection,
            graph: partiallyClusteredGraph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAIDecisions,
            config: .default,
            clipRect: clipRect
        )
        #expect(verified.suggestions.contains { $0.category == .personName && $0.isEnabled })
    }

    @Test("只有遗漏原始行而没有普通槽位时仍走投影决策")
    func projectionWithOnlyRawFallbackHasDecisionContent() {
        let lines = [
            OCRLine(
                index: 0,
                text: "联系人：陈晓",
                bounds: PixelRect(x: 40, y: 60, width: 200, height: 20)
            ),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let partiallyClusteredGraph = graphExcludingLineFromClusters(0, graph: graph)
        let projection = AIProjection.build(
            graph: partiallyClusteredGraph,
            ruleResult: ruleResult,
            ocrLines: lines,
            visualDetections: []
        )

        #expect(projection.slotsByID.isEmpty)
        #expect(projection.rawFallbackLineIndices == [0])
        #expect(projection.hasDecisionContent)
        #expect(
            OpenAIDecisionsEngine.buildQuestions(from: projection)
                == [
                    DecisionsQuestionItem(
                        id: "S\(AIInputCompletenessValidator.rawLineID(for: 0))",
                        type: "choice",
                        question: "根据打码要求，遗漏 OCR 行 [#\(AIInputCompletenessValidator.rawLineID(for: 0))]（未进入结构投影）应保留还是按哪一敏感类别打码？",
                        options: OpenAIDecisionsEngine.choiceOptions
                    ),
                ]
        )
    }

    @Test("思考控制参数按固定顺序降级且不会循环")
    func endpointThinkingNegotiationIsBounded() async {
        let key = EndpointCapabilityCache.Key(
            baseURL: URL(string: "https://example.test/v1")!,
            modelName: "mock-model"
        )
        let cache = EndpointCapabilityCache()
        var visited: [EndpointThinkingMode] = []
        var next: EndpointThinkingMode? = EndpointCapabilityCache.negotiationOrder.first

        while let mode = next {
            visited.append(mode)
            next = await cache.nextThinkingMode(after: mode, for: key)
            #expect(next != mode)
        }

        #expect(visited == EndpointCapabilityCache.negotiationOrder)
        #expect(await cache.nextThinkingMode(after: nil, for: key) == nil)
    }

    @Test("思考参数载荷使用 low，且标准模式不附加未声明字段")
    func negotiatedPayloadUsesLowReasoningEffort() {
        let lowPayload = OpenAICompatibleEngine.makeNegotiatedPayload(
            modelName: "mock-model",
            systemPrompt: "system",
            userPrompt: "user",
            formatTier: .none,
            thinkingMode: .reasoningEffortLow,
            maxTokens: 160
        )
        #expect(lowPayload["reasoning_effort"] as? String == "low")
        #expect(lowPayload["reasoning"] == nil)
        #expect(lowPayload["thinking"] == nil)

        let standardPayload = OpenAICompatibleEngine.makeNegotiatedPayload(
            modelName: "mock-model",
            systemPrompt: "system",
            userPrompt: "user",
            formatTier: .none,
            thinkingMode: .standard,
            maxTokens: 160
        )
        #expect(standardPayload["reasoning_effort"] == nil)
        #expect(standardPayload["reasoning"] == nil)
        #expect(standardPayload["thinking"] == nil)
    }

    @Test("OpenAI 兼容端输出预算把遗漏原始行计入决策项")
    func decisionBudgetCountsRawFallbackLines() {
        #expect(OpenAICompatibleEngine.projectionDecisionMaxTokens(decisionItemCount: 40) == 416)
        #expect(OpenAICompatibleEngine.projectionDecisionMaxTokens(decisionItemCount: 0) == 160)
        #expect(OpenAICompatibleEngine.projectionDecisionMaxTokens(decisionItemCount: 400) == 1024)
    }
}
