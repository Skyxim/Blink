import CoreGraphics
import Foundation
import ImageIO
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("候选切分、MCSN 序列化、O(1) 决策解析、高敏涂黑闸门与云端决策引擎测试", .timeLimit(.minutes(1)))
struct NodeDecisionPipelineTests {
    // MARK: - 1. CandidateSpanTokenizer

    @Test("CandidateSpanTokenizer 过滤停用词与高敏 ⟦Rn⟧ 区间，并预计算精确词级 PixelRect")
    func candidateSpanTokenizerStopWordsMaskingAndPixelRect() {
        let lineText = "请把底价 86.5万 发给林远航，卡号 sk-proj-AbCdEf1234567890XyZ"
        let line = OCRLine(index: 0, text: lineText, bounds: PixelRect(x: 100, y: 50, width: 500, height: 24))
        let keyRange = lineText.range(of: "sk-proj-AbCdEf1234567890XyZ")!

        let spans = CandidateSpanTokenizer.tokenize(
            line: line,
            maskedOutRanges: [keyRange],
            structuralContext: .chat(role: .incomingLeft, isSenderName: false, boundFaceID: CandidateNodeID("F1")),
            hasCustomDirective: false
        )

        let surfaces = spans.map(\.surfaceText)
        // 停用词“请”“把”不应成为独立候选；高敏密钥区间必须被剥离。
        #expect(!surfaces.contains("请"))
        #expect(!surfaces.contains("把"))
        #expect(!surfaces.contains(where: { $0.contains("sk-proj") }))
        #expect(surfaces.contains(where: { $0.contains("86.5万") }))
        #expect(surfaces.contains(where: { $0.contains("林远航") }))

        // 每个候选节点必须具备位于原行 bounds 内的非空子级 PixelRect
        for span in spans {
            #expect(!span.resolvedRegions.isEmpty)
            let rect = span.resolvedRegions[0].rect
            #expect(rect.minX >= line.bounds.rect.minX - 0.1)
            #expect(rect.maxX <= line.bounds.rect.maxX + 0.1)
            #expect(rect.width < line.bounds.rect.width)
        }
    }

    // MARK: - 2. StructuredPromptSerializer & SceneGraphChunker (Sticky Table Header)

    @Test("StructuredPromptSerializer 与 SceneGraphChunker 支持 MCSN 编码与跨片 Sticky Table Header")
    func mcsnSerializationAndStickyTableHeaderChunking() {
        var lines: [OCRLine] = [
            OCRLine(index: 0, text: "姓名", bounds: PixelRect(x: 20, y: 20, width: 80, height: 24), isTitle: true),
            OCRLine(index: 1, text: "实发工资", bounds: PixelRect(x: 220, y: 20, width: 100, height: 24), isTitle: true),
        ]
        var idx = 2
        for row in 1 ... 10 {
            let y = CGFloat(20 + row * 36)
            lines.append(OCRLine(index: idx, text: "测试员工姓名\(row)", bounds: PixelRect(x: 20, y: y, width: 140, height: 22)))
            idx += 1
            lines.append(OCRLine(index: idx, text: "¥\(40000 + row * 1200)", bounds: PixelRect(x: 220, y: y, width: 100, height: 22)))
            idx += 1
        }

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: [],
            imageSize: CGSize(width: 600, height: 500),
            cropRect: PixelRect(x: 0, y: 0, width: 600, height: 500)
        )

        let fullMCSN = StructuredPromptSerializer.serialize(sceneGraph: graph)
        #expect(fullMCSN.contains("@T1 [C1:姓名 | C2:实发工资]"))
        #expect(fullMCSN.contains("r1:"))
        #expect(fullMCSN.contains("r10:"))

        // 使用极小 Token 预算触发分片，校验每片均自动携带 Sticky Table Header 且全局节点编号唯一不重置
        let chunks = SceneGraphChunker.makeChunks(sceneGraph: graph, maxTokensPerChunk: 95)
        #expect(chunks.count >= 2)
        for chunk in chunks {
            #expect(chunk.text.contains("@T1 [C1:姓名 | C2:实发工资]"))
        }

        let allChunkIDs = chunks.flatMap(\.candidateNodeIDs)
        #expect(allChunkIDs.count == Set(allChunkIDs).count)
    }

    // MARK: - 3. CompactDecisionParser

    @Test("CompactDecisionParser 正确解析紧凑编码、剥离 <think> 与 Markdown 代码块并兼容 JSON 数组")
    func compactDecisionParserFormatsAndThinkStripping() {
        let raw = """
        <think>
        用户要求打码对方头像 F1、昵称 N1、底价 N2、收款码 B1 与工资列 @T1.C3，保留本人头像 F2。
        </think>
        ```text
        N0:o, F1:v, N1:p, N2:f, -F2, B1:v, @T1.C3:f
        ```
        """

        let parsed = CompactDecisionParser.parse(raw)
        #expect(parsed.count == 7)
        #expect(parsed[0] == NodeDecision(nodeID: CandidateNodeID("N0"), action: .redact, category: .organization, confidence: 1.0))
        #expect(parsed[1] == NodeDecision(nodeID: CandidateNodeID("F1"), action: .redact, category: .face, confidence: 1.0))
        #expect(parsed[2] == NodeDecision(nodeID: CandidateNodeID("N1"), action: .redact, category: .personName, confidence: 1.0))
        #expect(parsed[3] == NodeDecision(nodeID: CandidateNodeID("N2"), action: .redact, category: .financial, confidence: 1.0))
        #expect(parsed[4] == NodeDecision(nodeID: CandidateNodeID("F2"), action: .keep, category: .face, confidence: 1.0))
        #expect(parsed[5] == NodeDecision(nodeID: CandidateNodeID("B1"), action: .redact, category: .barcode, confidence: 1.0))
        #expect(parsed[6] == NodeDecision(nodeID: CandidateNodeID("@T1.C3"), action: .redact, category: .financial, confidence: 1.0))

        // 兼容 JSON 形态
        let jsonRaw = #"{"hits":["N1:p","-F2","@T1.C1:o"]}"#
        let fromJSON = CompactDecisionParser.parse(jsonRaw)
        #expect(fromJSON.count == 3)
        #expect(fromJSON[1].action == .keep)

        // 空输出与 NONE
        #expect(CompactDecisionParser.parse("NONE").isEmpty)
        #expect(CompactDecisionParser.parse("  ").isEmpty)
    }

    // MARK: - 4. NodeDecisionResolver（O(1) 反查 / 列级保表头 / .keep 红线 / 60% 熔断 / 置信度分层）

    @Test("NodeDecisionResolver 正确执行 O(1) 查表、列级保表头、高敏不可豁免、60% 面积熔断与置信度分层")
    func nodeDecisionResolverSafetyValvesAndConfidenceTiering() {
        let cropRect = PixelRect(x: 0, y: 0, width: 1000, height: 600)
        let lines: [OCRLine] = [
            // 表格表头与两行数据
            OCRLine(index: 0, text: "姓名", bounds: PixelRect(x: 40, y: 40, width: 80, height: 24), isTitle: true),
            OCRLine(index: 1, text: "实发工资", bounds: PixelRect(x: 260, y: 40, width: 110, height: 24), isTitle: true),
            OCRLine(index: 2, text: "周文博", bounds: PixelRect(x: 40, y: 90, width: 80, height: 22)),
            OCRLine(index: 3, text: "¥52,400", bounds: PixelRect(x: 260, y: 90, width: 100, height: 22)),
            OCRLine(index: 4, text: "许佳琪", bounds: PixelRect(x: 40, y: 136, width: 80, height: 22)),
            OCRLine(index: 5, text: "¥46,800", bounds: PixelRect(x: 260, y: 136, width: 100, height: 22)),
            // 含密钥的普通文本节点（用于测试 .keep 红线）
            OCRLine(index: 6, text: "sk-proj-AbCdEf1234567890XyZ", bounds: PixelRect(x: 40, y: 210, width: 320, height: 22)),
        ]
        let faceRegion = PixelRect(x: 880, y: 200, width: 60, height: 60)
        let visuals: [VisualDetection] = [
            VisualDetection(category: .face, source: .face, style: .gaussianBlur, region: faceRegion, reason: "检测到人脸"),
        ]

        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: visuals,
            imageSize: CGSize(width: 1000, height: 600),
            cropRect: cropRect
        )

        let secretNodeID = graph.candidatesByID.values.first { $0.surfaceText.contains("sk-proj") }!.id
        let nameNodeID = graph.tableColumnsByID[CandidateNodeID("@T1.C1")]!.cellNodeIDs[0]

        let decisions: [NodeDecision] = [
            // 列级展开：仅打码数据单元格，表头“实发工资”不打码
            NodeDecision(nodeID: CandidateNodeID("@T1.C2"), action: .redact, category: .financial, confidence: 0.92),
            // 中置信度软建议（[0.35, 0.65) -> isEnabled = false 且带百分比提示）
            NodeDecision(nodeID: nameNodeID, action: .redact, category: .personName, confidence: 0.48),
            // 显式保留本人头像 F1 -> 允许豁免
            NodeDecision(nodeID: CandidateNodeID("F1"), action: .keep, category: .face, confidence: 0.95),
            // 企图 .keep 高敏密钥节点 -> 严禁豁免！
            NodeDecision(nodeID: secretNodeID, action: .keep, category: .credential, confidence: 0.99),
            // 幻觉编造 ID -> 安全丢弃
            NodeDecision(nodeID: CandidateNodeID("N999"), action: .redact, category: .custom, confidence: 1.0),
        ]

        let resolved = NodeDecisionResolver.resolve(
            decisions: decisions,
            in: graph,
            ocrLines: lines,
            engineID: .openAIDecisions,
            config: .default,
            thresholdPolicy: DecisionThresholdPolicy(autoRedactThreshold: 0.65, candidateSuggestionThreshold: 0.35),
            allowsExplicitKeepOverride: true,
            hasCustomDirective: true,
            clipRect: cropRect
        )

        #expect(resolved.discardedNodeIDs == [CandidateNodeID("N999")])
        #expect(!resolved.areaCircuitBreakerTriggered)

        // 列级展开的 2 个工资单元格均为 enabled，且不包含表头坐标 y=40
        let salarySuggestions = resolved.suggestions.filter { $0.category == .financial }
        #expect(salarySuggestions.count == 2)
        for s in salarySuggestions {
            #expect(s.isEnabled == true)
            #expect(s.reason == "实发工资列")
            #expect(s.regions[0].rect.minY > 70)
        }

        // 0.48 中置信度节点进入待确认软建议列表（isEnabled == false）
        let softName = resolved.suggestions.first { $0.category == .personName }
        #expect(softName != nil)
        #expect(softName?.isEnabled == false)
        #expect(softName?.reason?.contains("48%") == true)

        // F1 被允许豁免且 ID 与快速通道稳定视觉 ID 完全一致；高敏密钥绝不被加入 keptFastSuggestionIDs
        let expectedFaceID = RedactionMerger.stableVisualID(category: .face, region: faceRegion)
        #expect(resolved.keptFastSuggestionIDs == [expectedFaceID])

        // 大面积涂黑熔断测试（无自定义指令，新增启用区域超过 60% 选区面积 -> 全部降级 isEnabled = false）
        let hugeCrop = PixelRect(x: 0, y: 0, width: 200, height: 100)
        let hugeLine = OCRLine(index: 0, text: "超大覆盖测试文本", bounds: PixelRect(x: 0, y: 0, width: 200, height: 80))
        let hugeGraph = ScreenLayoutAnalyzer.analyze(
            ocrLines: [hugeLine],
            visualDetections: [],
            imageSize: CGSize(width: 200, height: 100),
            cropRect: hugeCrop
        )
        let hugeDecisions = hugeGraph.candidatesByID.keys.map {
            NodeDecision(nodeID: $0, action: .redact, category: .custom, confidence: 1.0)
        }
        let breakerResult = NodeDecisionResolver.resolve(
            decisions: hugeDecisions,
            in: hugeGraph,
            ocrLines: [hugeLine],
            engineID: .foundationModels,
            config: .default,
            allowsExplicitKeepOverride: false,
            hasCustomDirective: false,
            clipRect: hugeCrop
        )
        #expect(breakerResult.areaCircuitBreakerTriggered == true)
        #expect(!breakerResult.suggestions.isEmpty)
        #expect(breakerResult.suggestions.allSatisfy { !$0.isEnabled })
    }

    @Test("决策信封区分无命中与畸形/截断状态，宽松文本不再误认解释数字")
    func decisionEnvelopeParserStrictStates() {
        let empty = DecisionEnvelopeParser.parse("{}")
        #expect(empty.parseStatus == .noFindings)
        #expect(empty.isEmpty)

        let malformed = DecisionEnvelopeParser.parse(#"{"person_name": "not-an-array"}"#)
        #expect(!malformed.parseStatus.isUsable)

        let prose = DecisionEnvelopeParser.parse("我发现第 2 行可能敏感")
        #expect(!prose.parseStatus.isUsable)
        #expect(prose.slotHits.isEmpty)

        let token = DecisionEnvelopeParser.parse("#2 credential")
        #expect(token.parseStatus.isUsable)
        #expect(token.slotHits.first?.slotID == 2)
    }

    @Test("Decisions API 缺项、重复、非法 ID 与截断响应均不被当作无命中")
    func decisionsResponseCompletenessStates() throws {
        let line = OCRLine(index: 0, text: "联系人：张三", bounds: PixelRect(x: 20, y: 20, width: 200, height: 24))
        let graph = ScreenTextGraphBuilder.build(ocrLines: [line], imageSize: CGSize(width: 300, height: 100), cropRect: PixelRect(x: 0, y: 0, width: 300, height: 100))
        let rule = RuleProjection.analyze(graph: graph, ocrLines: [line], config: .default)
        let projection = AIProjection.build(graph: graph, ruleResult: rule, ocrLines: [line], visualDetections: [])
        guard let slotID = projection.slotsByID.keys.first else {
            Issue.record("synthetic projection should contain a slot")
            return
        }

        let missing = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
            data: Data(#"{"answers":{}}"#.utf8),
            projection: projection,
            expectedIDs: [slotID]
        )
        #expect(!missing.parseStatus.isUsable)

        let duplicate = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
            data: Data("""
            {"answers":[
              {"name":"S\(slotID)","choice":"personName","confidence":0.9},
              {"name":"S\(slotID)","choice":"phone","confidence":0.8}
            ]}
            """.utf8),
            projection: projection
        )
        #expect(!duplicate.parseStatus.isUsable)

        let unknown = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
            data: Data(#"{"answers":{"S999999":{"choice":"personName","confidence":0.9}}}"#.utf8),
            projection: projection
        )
        #expect(!unknown.parseStatus.isUsable)

        let truncated = Data(#"{"answers":[],"finish_reason":"length"}"#.utf8)
        #expect(OpenAIDecisionsEngine.rawResponseHasTruncation(truncated))

        #expect(throws: DecisionsAPIError.self) {
            _ = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
                data: Data("""
                {"answers":[
                  {"name":"S\(slotID)","choice":"personName","confidence":1.5}
                ]}
                """.utf8),
                projection: projection,
                expectedIDs: [slotID]
            )
        }
    }

    @Test("Decisions 问题超过协议上限时自动分批覆盖全部槽位")
    func decisionsQuestionBatchingCoversAllSlots() {
        let lines = (0 ..< 6).map { idx in
            OCRLine(
                index: idx,
                text: "第\(idx)行：联系人张三\(idx)",
                bounds: PixelRect(x: 20, y: CGFloat(20 + idx * 30), width: 220, height: 22)
            )
        }
        let crop = PixelRect(x: 0, y: 0, width: 400, height: 260)
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: CGSize(width: 400, height: 260), cropRect: crop)
        let rule = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let projection = AIProjection.build(graph: graph, ruleResult: rule, ocrLines: lines, visualDetections: [])
        let batches = OpenAIDecisionsEngine.batchedQuestions(from: projection, maxQuestions: 1)
        let ids = batches.flatMap { $0.map(\.id) }
        #expect(ids.count == projection.slotsByID.count + projection.rawFallbackLineIndices.count)
        #expect(Set(ids).count == ids.count)
        #expect(batches.allSatisfy { $0.count <= 1 })
    }

    @Test("跨批次面积保护累计生效并保持待确认")
    func crossBatchAreaProtection() {
        let clip = PixelRect(x: 0, y: 0, width: 100, height: 100)
        let first = RedactionSuggestion(
            id: SuggestionID("a"),
            regions: [PixelRect(x: 0, y: 0, width: 35, height: 100)],
            category: .custom,
            source: .semantic(engineID: "mock"),
            style: .solidBlock,
            isEnabled: true
        )
        let area = NodeDecisionResolver.computeEnabledArea(in: [first])
        #expect(area == 3500)
        #expect(area + 3500 > clip.rect.width * clip.rect.height * DecisionVerifier.maxAutoEnabledAreaRatio)

        // 已有 35% 启用面积时，新的 35% 批次在累计后必须降级为待确认。
        let line = OCRLine(index: 0, text: "测试", bounds: PixelRect(x: 0, y: 0, width: 35, height: 100))
        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: [line],
            visualDetections: [],
            imageSize: CGSize(width: 100, height: 100),
            cropRect: clip
        )
        let candidateIDs = graph.candidatesByID.keys
        let decisions = candidateIDs.map {
            NodeDecision(nodeID: $0, action: .redact, category: .custom, confidence: 1.0)
        }
        let result = NodeDecisionResolver.resolve(
            decisions: decisions,
            in: graph,
            ocrLines: [line],
            engineID: .openAICompatible,
            config: .default,
            clipRect: clip,
            existingEnabledArea: 3500
        )
        #expect(result.areaCircuitBreakerTriggered)
        #expect(result.suggestions.allSatisfy { !$0.isEnabled })
    }

    @Test("Decisions API 预脱敏 gate 失败时阻断整个远程调用")
    func decisionsGateBlocksRequest() async throws {
        let lines = [
            OCRLine(index: 0, text: "联系人：张三", bounds: PixelRect(x: 20, y: 20, width: 200, height: 24)),
        ]
        let cropRect = PixelRect(x: 0, y: 0, width: 300, height: 100)
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: CGSize(width: 300, height: 100), cropRect: cropRect)
        let rule = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let projection = AIProjection.build(graph: graph, ruleResult: rule, ocrLines: lines, visualDetections: [])
        let config = DecisionsAPIConfig(
            provider: .openAI,
            baseURL: "https://openai-decisions.test/v1",
            modelName: "gpt-6-luna"
        )
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [DecisionsMockURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let counter = LockedBox(0)
        DecisionsMockURLProtocol.setHandler(forHost: "openai-decisions.test") { _ in
            counter.set(counter.get() + 1)
            throw URLError(.badServerResponse)
        }
        let engine = OpenAIDecisionsEngine(
            configProvider: { config },
            secretStore: InMemoryDecisionSecretStore(secret: "test-secret-placeholder"),
            session: session
        )
        let input = SemanticDecisionInput(
            sceneGraph: ScreenSceneGraph(
                imageSize: .zero,
                cropRect: cropRect,
                regions: [],
                maskedLines: [],
                candidateSpansByLine: [:],
                candidatesByID: [:],
                tableColumnsByID: [:]
            ),
            textGraph: graph,
            ruleProjection: rule,
            aiProjection: projection,
            prompt: SemanticPromptBuilder.build(preset: BuiltInPromptPresets.general, customDirective: nil),
            somImageProvider: { nil },
            decisionsAPIConfig: config
        )

        var degrades: [DegradeReason] = []
        for try await event in engine.decide(input) {
            if case let .degraded(reason) = event { degrades.append(reason) }
        }
        #expect(counter.get() == 0)
        #expect(degrades.contains { $0.localizedMessage.contains("阻断") })
    }

    // MARK: - 5. LocalPreRedactionGate（真实像素级 RGB(0,0,0) 校验 + 文本防泄露熔断）

    @Test("LocalPreRedactionGate 真实像素级验证高敏涂黑区域所有像素严格为 RGB(0,0,0) 且阻断原文泄露")
    func localPreRedactionGateRealPixelVerificationAndLeakBlocking() throws {
        // 创建 1600×900 亮红色测试图（非对称坐标，同时验证降采样 <= 1024px 与 Y 轴坐标映射无翻转错误）
        let imageSize = CGSize(width: 1600, height: 900)
        let cropRect = PixelRect(x: 0, y: 0, width: 1600, height: 900)
        let redImage = Self.makeSolidColorImage(size: imageSize, r: 0.92, g: 0.18, b: 0.12)

        // 高敏密钥位于左上偏上区域（y = 60..100，明显非居中，可立即暴露任何 Y 轴翻转 bug）
        let highSensitiveRect = PixelRect(x: 120, y: 60, width: 400, height: 40)
        let visualFace = VisualDetection(
            category: .face,
            source: .face,
            style: .gaussianBlur,
            region: PixelRect(x: 1200, y: 500, width: 120, height: 120),
            reason: "检测到人脸"
        )
        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: [
                OCRLine(index: 0, text: "KEY=sk-proj-AbCdEf1234567890XyZ", bounds: highSensitiveRect),
            ],
            visualDetections: [visualFace],
            imageSize: imageSize,
            cropRect: cropRect
        )

        let gate = LocalPreRedactionGate(maxEdge: 1024, jpegQuality: 0.80, maskExpansionRatio: 0.20)

        // 1. 文本通道防泄露校验：若文本仍含明文密钥，必须抛错熔断！
        #expect(throws: PreRedactionGateError.highSensitivityTextLeakDetected) {
            _ = try gate.preparePreRedactedSoMImage(
                from: redImage,
                cropRect: cropRect,
                sceneGraph: graph,
                highSensitivityRects: [highSensitiveRect],
                maskedSceneText: "KEY=sk-proj-AbCdEf1234567890XyZ",
                sensitiveOriginals: ["sk-proj-AbCdEf1234567890XyZ"]
            )
        }

        // 2. 正常脱敏渲染：逐像素校验高敏区域内每个像素严格为 R=0, G=0, B=0, A=255！
        let rendered = try gate.renderPreRedactedSoMCGImage(
            from: redImage,
            cropRect: cropRect,
            sceneGraph: graph,
            highSensitivityRects: [highSensitiveRect],
            maskedSceneText: "KEY=⟦R1⟧",
            sensitiveOriginals: ["sk-proj-AbCdEf1234567890XyZ"]
        )

        #expect(rendered.cgImage.width <= 1024)
        #expect(rendered.cgImage.height <= 1024)
        #expect(rendered.maskedCount == 1)
        #expect(rendered.maskedBitmapRects.count == 1)

        // 独立把 rendered.cgImage 绘制到 RGBA 缓冲区做真实像素读取断言
        let rgba = Self.readRGBAPixels(from: rendered.cgImage)
        let maskedBox = rendered.maskedBitmapRects[0]
        let minX = Int(maskedBox.minX.rounded(.up))
        let maxX = Int(maskedBox.maxX.rounded(.down))
        let minY = Int(maskedBox.minY.rounded(.up))
        let maxY = Int(maskedBox.maxY.rounded(.down))
        #expect(maxX > minX && maxY > minY)

        var checkedPixels = 0
        for y in minY ..< maxY {
            for x in minX ..< maxX {
                let offset = (y * rendered.cgImage.width + x) * 4
                let r = rgba[offset]
                let g = rgba[offset + 1]
                let b = rgba[offset + 2]
                let a = rgba[offset + 3]
                #expect(r == 0 && g == 0 && b == 0 && a == 255, "non-black pixel at (\(x),\(y)): (\(r),\(g),\(b),\(a))")
                checkedPixels += 1
            }
        }
        #expect(checkedPixels > 500)

        // 对照校验：远离涂黑区域的底图像素仍然保持红色（确认不是整图变黑）
        let sampleX = rendered.cgImage.width - 20
        let sampleY = rendered.cgImage.height - 20
        let sampleOffset = (sampleY * rendered.cgImage.width + sampleX) * 4
        #expect(rgba[sampleOffset] > 180)
        #expect(rgba[sampleOffset + 1] < 80)

        // 3. 完整 JPEG 载荷可正常解码且不含拍摄设备/时间/GPS 等敏感元数据
        let payload = try gate.preparePreRedactedSoMImage(
            from: redImage,
            cropRect: cropRect,
            sceneGraph: graph,
            highSensitivityRects: [highSensitiveRect],
            maskedSceneText: "KEY=⟦R1⟧",
            sensitiveOriginals: ["sk-proj-AbCdEf1234567890XyZ"]
        )
        #expect(!payload.jpegData.isEmpty)
        #expect(payload.maskedHighSensitivityRegionCount == 1)
        let source = try #require(CGImageSourceCreateWithData(payload.jpegData as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        #expect(properties?[kCGImagePropertyGPSDictionary] == nil)
        #expect(properties?[kCGImagePropertyTIFFDictionary] == nil)
        if let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            #expect(exif[kCGImagePropertyExifDateTimeOriginal] == nil)
            #expect(exif[kCGImagePropertyExifUserComment] == nil)
            #expect(exif[kCGImagePropertyExifLensModel] == nil)
        }
    }

    // MARK: - 6. OpenAIDecisionsEngine & GeminiDecisionsEngine 批量问题构造与置信度解析

    @Test("OpenAIDecisionsEngine 与 GeminiDecisionsEngine 批量构造问题、发送预脱敏证据并正确解析校准置信度")
    func cloudDecisionsEnginesRequestAndConfidenceParsing() async throws {
        let cropRect = PixelRect(x: 0, y: 0, width: 800, height: 400)
        let lines = [
            OCRLine(index: 0, text: "林远航-星云", bounds: PixelRect(x: 100, y: 60, width: 120, height: 18)),
            OCRLine(index: 1, text: "底价 86.5万", bounds: PixelRect(x: 100, y: 86, width: 160, height: 24)),
        ]
        let visuals = [
            VisualDetection(category: .face, source: .face, style: .gaussianBlur, region: PixelRect(x: 24, y: 60, width: 52, height: 52), reason: "人脸"),
            VisualDetection(category: .face, source: .face, style: .gaussianBlur, region: PixelRect(x: 720, y: 180, width: 52, height: 52), reason: "人脸"),
        ]
        let graph = ScreenLayoutAnalyzer.analyze(
            ocrLines: lines,
            visualDetections: visuals,
            imageSize: CGSize(width: 800, height: 400),
            cropRect: cropRect
        )

        let openAIQuestions = OpenAIDecisionsEngine.buildQuestions(from: graph)
        #expect(openAIQuestions.contains { $0.id == "F1" && $0.type == "predicate" })
        #expect(openAIQuestions.contains { $0.id == "N0" && $0.type == "choice" && ($0.options?.contains("keep") == true) })

        // Mock OpenAI POST /v1/decisions 官方响应格式（answers 数组 + name + predicate probability + choice）
        let mockSession = Self.makeMockURLSession()
        let capturedOpenAIAuth = LockedBox<String?>(nil)
        let capturedOpenAIBody = LockedBox<Data?>(nil)
        let capturedOpenAIURL = LockedBox<String?>(nil)

        DecisionsMockURLProtocol.setHandler(forHost: "openai-decisions.test") { request in
            capturedOpenAIAuth.set(request.value(forHTTPHeaderField: "Authorization"))
            capturedOpenAIBody.set(Self.readBody(from: request))
            capturedOpenAIURL.set(request.url?.absoluteString)
            let body = Self.readBody(from: request)
            let requestObject = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let questionObjects = try #require(requestObject["questions"] as? [[String: Any]])
            let questionIDs = questionObjects.compactMap { $0["name"] as? String }
            let answers = questionIDs.map { id -> [String: Any] in
                switch id {
                case "N0":
                    return ["name": id, "type": "choice", "choice": "personName", "confidence": 0.91]
                case "F1":
                    return ["name": id, "type": "predicate", "probability": 0.88, "confidence": 0.88]
                case "F2":
                    return ["name": id, "type": "predicate", "probability": 0.08, "confidence": 0.92]
                default:
                    return ["name": id, "type": "choice", "choice": "keep", "confidence": 0.95]
                }
            }
            let responseObject: [String: Any] = ["answers": answers]
            let json = try JSONSerialization.data(withJSONObject: responseObject)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, json)
        }

        let secretStore = InMemoryDecisionSecretStore(secret: "test-secret-placeholder")
        let openAIConfig = DecisionsAPIConfig(
            provider: .openAI,
            baseURL: "https://openai-decisions.test/v1",
            modelName: "gpt-6-luna"
        )
        let openAIEngine = OpenAIDecisionsEngine(
            configProvider: { openAIConfig },
            secretStore: secretStore,
            session: mockSession
        )

        let dummySoM = PreRedactedSoMImage(jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]), pixelSize: CGSize(width: 100, height: 100), maskedHighSensitivityRegionCount: 1)
        let input = SemanticDecisionInput(
            sceneGraph: graph,
            prompt: SemanticPromptBuilder.build(preset: BuiltInPromptPresets.chat, customDirective: "保留我的头像 F2"),
            allowsExplicitKeepOverride: true,
            thresholdPolicy: .default,
            somImageProvider: { dummySoM },
            decisionsAPIConfig: openAIConfig
        )

        var openAIDecisions: [NodeDecision] = []
        for try await event in openAIEngine.decide(input) {
            if case let .decisions(batch) = event {
                openAIDecisions.append(contentsOf: batch)
            }
        }

        #expect(capturedOpenAIAuth.get() == "Bearer test-secret-placeholder")
        #expect(capturedOpenAIURL.get() == "https://openai-decisions.test/v1/decisions")
        let openAIBodyStr = String(decoding: capturedOpenAIBody.get() ?? Data(), as: UTF8.self)
        #expect(openAIBodyStr.contains("\"image_url\""))
        #expect(openAIBodyStr.contains("\"instructions\""))
        #expect(openAIBodyStr.contains("\"choices\""))
        #expect(openAIBodyStr.contains("gpt-6-luna"))
        #expect(openAIDecisions.contains { $0.nodeID == CandidateNodeID("N0") && $0.category == .personName && $0.confidence > 0.9 })
        #expect(openAIDecisions.contains { $0.nodeID == CandidateNodeID("F1") && $0.action == .redact && $0.category == .face })
        #expect(openAIDecisions.contains { $0.nodeID == CandidateNodeID("F2") && $0.action == .keep && $0.category == .face })

        // Mock Gemini POST /v1beta/decisions 官方响应格式（answers 字典 + noul / choice + x-goog-api-key 请求头）
        let capturedGeminiHeader = LockedBox<String?>(nil)
        let capturedGeminiURL = LockedBox<String?>(nil)
        let capturedGeminiBody = LockedBox<Data?>(nil)
        DecisionsMockURLProtocol.setHandler(forHost: "gemini-decisions.test") { request in
            capturedGeminiHeader.set(request.value(forHTTPHeaderField: "x-goog-api-key"))
            capturedGeminiURL.set(request.url?.absoluteString)
            capturedGeminiBody.set(Self.readBody(from: request))
            let body = Self.readBody(from: request)
            let requestObject = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let questionMap = try #require(requestObject["questions"] as? [String: Any])
            var answers: [String: Any] = [:]
            for id in questionMap.keys {
                switch id {
                case "N0":
                    answers[id] = ["type": "choice", "choice": "personName", "confidence": 0.52]
                case "F1":
                    answers[id] = ["type": "noul", "probability": 0.96, "confidence": 0.96]
                case "F2":
                    answers[id] = ["type": "noul", "probability": 0.08, "confidence": 0.92]
                default:
                    answers[id] = ["type": "choice", "choice": "keep", "confidence": 0.95]
                }
            }
            let json = try JSONSerialization.data(withJSONObject: ["answers": answers])
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, json)
        }

        let geminiConfig = DecisionsAPIConfig(
            provider: .gemini,
            baseURL: "https://gemini-decisions.test/v1beta",
            modelName: "gemini-decision-1"
        )
        let geminiEngine = GeminiDecisionsEngine(
            configProvider: { geminiConfig },
            secretStore: secretStore,
            session: mockSession
        )

        var geminiDecisions: [NodeDecision] = []
        for try await event in geminiEngine.decide(
            SemanticDecisionInput(
                sceneGraph: graph,
                prompt: input.prompt,
                allowsExplicitKeepOverride: false,
                somImageProvider: { dummySoM },
                decisionsAPIConfig: geminiConfig
            )
        ) {
            if case let .decisions(batch) = event {
                geminiDecisions.append(contentsOf: batch)
            }
        }

        #expect(capturedGeminiHeader.get() == "test-secret-placeholder")
        #expect(capturedGeminiURL.get()?.contains("test-secret-placeholder") == false)
        #expect(capturedGeminiURL.get() == "https://gemini-decisions.test/v1beta/decisions")
        let geminiBodyStr = String(decoding: capturedGeminiBody.get() ?? Data(), as: UTF8.self)
        #expect(geminiBodyStr.contains("\"model\":\"gemini-decision-1\""))
        #expect(geminiBodyStr.contains("\"noul\""))
        #expect(geminiBodyStr.contains("\"criteria\""))
        #expect(geminiBodyStr.contains("\"inline_data\""))
        #expect(geminiDecisions.first(where: { $0.nodeID == CandidateNodeID("N0") })?.confidence == 0.52)
        #expect(geminiDecisions.first(where: { $0.nodeID == CandidateNodeID("F1") })?.action == .redact)

        // 同时校验基于 AIProjection 的新版 slot 决策解析（S1/S2 -> ParsedDecisionEnvelope）
        let textGraph = ScreenTextGraphBuilder.build(
            ocrLines: lines,
            visualDetections: visuals,
            imageSize: CGSize(width: 800, height: 400),
            cropRect: cropRect
        )
        let ruleProjection = RuleProjection.analyze(graph: textGraph, ocrLines: lines, config: .default)
        let aiProjection = AIProjection.build(graph: textGraph, ruleResult: ruleProjection, ocrLines: lines, visualDetections: visuals)
        let slotIDs = aiProjection.slotsByID.keys.sorted()
        if let firstTextSlotID = slotIDs.first(where: { aiProjection.slotsByID[$0]?.isVisual == false }) {
            let projJSON = """
            {
              "answers": {
                "S\(firstTextSlotID)": {"type": "choice", "answer": "financial", "probability": 0.93, "confidence": 0.93}
              }
            }
            """
            let parsedEnv = try OpenAIDecisionsEngine.parseProjectionDecisionsResponse(
                data: Data(projJSON.utf8),
                projection: aiProjection,
                expectedIDs: [firstTextSlotID]
            )
            #expect(parsedEnv.slotHits.contains { $0.slotID == firstTextSlotID && $0.category == .financial })
        }
    }

    // MARK: - 7. SemanticEngineRouter 隐私红线（.auto 绝不路由云端 Decisions API）

    @Test("SemanticEngineRouter 严守隐私红线：auto 模式绝不回退云端 Decisions API，仅显式选择 decisionsAPI 才触发")
    func routerPrivacyBoundaryForCloudDecisionsAPI() async {
        let appleBlocked = LegacyUnavailableReportingStub(id: .foundationModels, reason: .deviceNotEligible)
        let openAIDecisionsStub = StubDecisionEngine(id: .openAIDecisions, status: .available)
        let geminiDecisionsStub = StubDecisionEngine(id: .geminiDecisions, status: .available)

        let configuredDecisions = DecisionsAPIConfig(provider: .gemini, baseURL: "https://example.test/v1beta", modelName: "gemini-decision-1")

        let autoRouter = SemanticEngineRouter(
            foundationModelsEngine: appleBlocked,
            embeddedMLXEngine: nil,
            openAICompatibleEngine: LegacyUnavailableReportingStub(id: .openAICompatible, reason: .aiUnavailable(message: "未配置")),
            settingsProvider: {
                AppSettings(
                    aiEnginePreference: .auto,
                    openAICompatible: OpenAICompatibleConfig(),
                    decisionsAPI: configuredDecisions
                )
            },
            openAIDecisionsEngine: openAIDecisionsStub,
            geminiDecisionsEngine: geminiDecisionsStub
        )

        // auto 模式下即使本地全不可用且 decisionsAPI 已就绪，也绝不路由到云端 Decisions API！
        if case .unavailable = await autoRouter.resolveDecisionEngine() {
            // 符合隐私红线
        } else {
            Issue.record("auto mode must NEVER route to cloud Decisions API")
        }

        // 用户显式选择 .decisionsAPI + provider == .gemini 时才路由至 GeminiDecisionsEngine
        let explicitInput = SemanticDecisionInput(
            sceneGraph: ScreenSceneGraph(imageSize: .zero, cropRect: PixelRect(.zero), regions: [], maskedLines: [], candidateSpansByLine: [:], candidatesByID: [:], tableColumnsByID: [:]),
            prompt: SemanticPromptBuilder.build(preset: nil, customDirective: nil),
            enginePreference: .decisionsAPI,
            decisionsAPIConfig: configuredDecisions
        )
        if case let .resolved(chosen) = await autoRouter.resolveDecisionEngine(for: explicitInput) {
            #expect(chosen.id == .geminiDecisions)
        } else {
            Issue.record("explicit decisionsAPI preference should resolve GeminiDecisionsEngine")
        }
    }

    // MARK: - 8. DefaultRedactionPipeline 场景图缓存复用与端到端联调

    @Test("DefaultRedactionPipeline 阶段一构建并缓存 ScreenSceneGraph，修改 Prompt 重跑零开销复用场景图")
    func pipelineCachesSceneGraphAndRunsDecisionEngineEndToEnd() async throws {
        let ocrStub = CountingOCRStub(lines: [
            OCRLine(index: 0, text: "姓名", bounds: PixelRect(x: 20, y: 20, width: 80, height: 24), isTitle: true),
            OCRLine(index: 1, text: "实发工资", bounds: PixelRect(x: 220, y: 20, width: 100, height: 24), isTitle: true),
            OCRLine(index: 2, text: "周文博", bounds: PixelRect(x: 20, y: 70, width: 80, height: 22)),
            OCRLine(index: 3, text: "¥52,400", bounds: PixelRect(x: 220, y: 70, width: 100, height: 22)),
            OCRLine(index: 4, text: "许佳琪", bounds: PixelRect(x: 20, y: 112, width: 80, height: 22)),
            OCRLine(index: 5, text: "¥46,800", bounds: PixelRect(x: 220, y: 112, width: 100, height: 22)),
        ])

        let decisionStub = RecordingDecisionEngineStub()
        let pipeline = DefaultRedactionPipeline(
            ocrService: ocrStub,
            visualDetector: EmptyVisualStub(),
            semanticEngine: nil,
            decisionEngine: decisionStub
        )

        let docID = UUID()
        let cropRect = PixelRect(x: 0, y: 0, width: 420, height: 180)
        let image = Self.makeSolidColorImage(size: CGSize(width: 420, height: 180), r: 1, g: 1, b: 1)

        var firstSemantic: [RedactionSuggestion] = []
        for try await event in pipeline.run(
            RedactionRequest(
                documentID: docID,
                image: image,
                cropRect: cropRect,
                config: RedactionConfig(enableNaturalLanguageNER: false, enableSemanticAI: true),
                preset: BuiltInPromptPresets.finance,
                customDirective: nil,
                skipFastChannel: false
            )
        ) {
            if case let .suggestions(items, .semantic) = event {
                firstSemantic.append(contentsOf: items)
            }
        }

        #expect(await ocrStub.calls == 1)
        #expect(firstSemantic.count == 2)
        #expect(firstSemantic.allSatisfy { $0.category == .financial && $0.reason == "实发工资列" })

        let cachedGraph = await pipeline.cachedSceneGraph(documentID: docID, cropRect: cropRect, languages: RedactionConfig.default.ocrLanguages)
        #expect(cachedGraph != nil)
        #expect(cachedGraph?.tableColumnsByID[CandidateNodeID("@T1.C2")] != nil)

        // 修改 Prompt 且 skipFastChannel = true 重跑：直接复用缓存 SceneGraph，零 OCR 重新调用！
        var rerunSemantic: [RedactionSuggestion] = []
        for try await event in pipeline.run(
            RedactionRequest(
                documentID: docID,
                image: image,
                cropRect: cropRect,
                config: RedactionConfig(enableNaturalLanguageNER: false, enableSemanticAI: true),
                preset: BuiltInPromptPresets.general,
                customDirective: "只打码实发工资列",
                skipFastChannel: true
            )
        ) {
            if case let .suggestions(items, .semantic) = event {
                rerunSemantic.append(contentsOf: items)
            }
        }

        #expect(await ocrStub.calls == 1)
        #expect(await decisionStub.callCount == 2)
        #expect(await decisionStub.receivedGraphs[0] == decisionStub.receivedGraphs[1])
        #expect(rerunSemantic.count == 2)
    }

    // MARK: - 9. StructuredFastMatcher 快速通道结构直驱与防误报保护

    @Test("StructuredFastMatcher 支持 KV 敏感键直驱、表格敏感列直驱保表头、NER 标签防误报及跨栏防误拼")
    func structuredFastMatcherKVTableDirectDriveAndFalsePositiveProtection() async throws {
        let cropRect = PixelRect(x: 0, y: 0, width: 900, height: 600)

        // 1. KV 敏感键直驱（收货人：王明、密码：Abc!99、收货地址：上海市浦东新区）
        let kvLines = [
            OCRLine(index: 0, text: "收货人：王明", bounds: PixelRect(x: 40, y: 40, width: 200, height: 22)),
            OCRLine(index: 1, text: "密码：Abc!99", bounds: PixelRect(x: 40, y: 80, width: 200, height: 22)),
            OCRLine(index: 2, text: "收货地址：上海市浦东新区世纪大道100号", bounds: PixelRect(x: 40, y: 120, width: 420, height: 22)),
            OCRLine(index: 3, text: "备注：公开说明", bounds: PixelRect(x: 40, y: 160, width: 200, height: 22)),
        ]
        let kvGraph = ScreenLayoutAnalyzer.analyze(
            ocrLines: kvLines,
            visualDetections: [],
            imageSize: CGSize(width: 900, height: 600),
            cropRect: cropRect
        )
        let kvMatches = StructuredFastMatcher.match(in: kvGraph, ocrLines: kvLines, config: .default)
        let kvMatchedByText = Dictionary(grouping: kvMatches, by: \.matchedText)

        #expect(kvMatchedByText["王明"]?.first?.category == .personName)
        #expect(kvMatchedByText["Abc!99"]?.first?.category == .credential)
        #expect(kvMatches.contains { $0.category == .address && $0.matchedText.contains("上海市") })
        // 100% 保护左侧键名，且普通非敏感键“备注”不误打码
        #expect(!kvMatches.contains { $0.matchedText.contains("收货人") || $0.matchedText.contains("密码") || $0.matchedText.contains("公开说明") })

        // 验证遵循 config.resolvedStyle(for:)（关闭 unifyRedactionStyle 时凭证为 solidBlock）
        let categorizedConfig = RedactionConfig(defaultTextRedactionStyle: .pixelate, unifyRedactionStyle: false)
        let categorizedMatches = StructuredFastMatcher.match(in: kvGraph, ocrLines: kvLines, config: categorizedConfig)
        #expect(categorizedMatches.first { $0.matchedText == "Abc!99" }?.style == .solidBlock)
        #expect(categorizedMatches.first { $0.matchedText == "王明" }?.style == .pixelate)

        // 2. 表格敏感列直驱（保表头）：员工姓名列打码数据行、不打表头；餐补标准列不打码
        let tableLines = [
            OCRLine(index: 0, text: "员工姓名", bounds: PixelRect(x: 40, y: 40, width: 100, height: 24), isTitle: true),
            OCRLine(index: 1, text: "实发工资", bounds: PixelRect(x: 240, y: 40, width: 100, height: 24), isTitle: true),
            OCRLine(index: 2, text: "餐补标准", bounds: PixelRect(x: 440, y: 40, width: 100, height: 24), isTitle: true),
            OCRLine(index: 3, text: "周文博", bounds: PixelRect(x: 40, y: 90, width: 90, height: 22)),
            OCRLine(index: 4, text: "¥52,400", bounds: PixelRect(x: 240, y: 90, width: 100, height: 22)),
            OCRLine(index: 5, text: "¥800", bounds: PixelRect(x: 440, y: 90, width: 70, height: 22)),
            OCRLine(index: 6, text: "许佳琪", bounds: PixelRect(x: 40, y: 132, width: 90, height: 22)),
            OCRLine(index: 7, text: "¥46,800", bounds: PixelRect(x: 240, y: 132, width: 100, height: 22)),
            OCRLine(index: 8, text: "¥800", bounds: PixelRect(x: 440, y: 132, width: 70, height: 22)),
        ]
        let tableGraph = ScreenLayoutAnalyzer.analyze(
            ocrLines: tableLines,
            visualDetections: [],
            imageSize: CGSize(width: 900, height: 600),
            cropRect: cropRect
        )
        let tableMatches = StructuredFastMatcher.match(in: tableGraph, ocrLines: tableLines, config: .default)
        let tableHitTexts = Set(tableMatches.map(\.matchedText))
        #expect(tableHitTexts == Set(["周文博", "许佳琪", "¥52,400", "¥46,800"]))
        #expect(!tableHitTexts.contains("员工姓名"))
        #expect(!tableHitTexts.contains("实发工资"))
        #expect(!tableHitTexts.contains("¥800"))

        // 3. NER 标签防误报保护：模拟表头和 KV 左键上的 NER 误报，验证被严格过滤而保留右值命中
        let fakeHeaderNER = RuleMatch(
            ruleID: NaturalLanguageNERDetector.ruleID,
            category: .personName,
            source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
            style: .pixelate,
            reason: "NER误报表头",
            isEnabled: true,
            spans: [LineSpan(lineIndex: 0, range: tableLines[0].text.startIndex ..< tableLines[0].text.endIndex)],
            matchedText: "员工姓名"
        )
        let validCellNER = RuleMatch(
            ruleID: NaturalLanguageNERDetector.ruleID,
            category: .personName,
            source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
            style: .pixelate,
            reason: "NER数据行",
            isEnabled: true,
            spans: [LineSpan(lineIndex: 3, range: tableLines[3].text.startIndex ..< tableLines[3].text.endIndex)],
            matchedText: "周文博"
        )
        let filteredTableNER = StructuredFastMatcher.filterProtectedLabelMatches(
            [fakeHeaderNER, validCellNER],
            in: tableGraph,
            ocrLines: tableLines
        )
        #expect(filteredTableNER.map(\.matchedText) == ["周文博"])

        let kvKeyRange = kvLines[0].text.range(of: "收货人")!
        let kvValRange = kvLines[0].text.range(of: "王明")!
        let fakeKVKeyNER = RuleMatch(
            ruleID: NaturalLanguageNERDetector.ruleID,
            category: .personName,
            source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
            style: .pixelate,
            reason: "NER误报左键",
            isEnabled: true,
            spans: [LineSpan(lineIndex: 0, range: kvKeyRange)],
            matchedText: "收货人"
        )
        let validKVValNER = RuleMatch(
            ruleID: NaturalLanguageNERDetector.ruleID,
            category: .personName,
            source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
            style: .pixelate,
            reason: "NER右值",
            isEnabled: true,
            spans: [LineSpan(lineIndex: 0, range: kvValRange)],
            matchedText: "王明"
        )
        let filteredKVNER = StructuredFastMatcher.filterProtectedLabelMatches(
            [fakeKVKeyNER, validKVValNER],
            in: kvGraph,
            ocrLines: kvLines
        )
        #expect(filteredKVNER.map(\.matchedText) == ["王明"])

        // 4. 跨 Region 防误拼保护：侧栏行尾与主区行首即使拼起来形似 sk- 密钥也不得跨区误拼
        let multiColLines = [
            OCRLine(index: 0, text: "导航概览", bounds: PixelRect(x: 24, y: 100, width: 100, height: 22)),
            OCRLine(index: 1, text: "项目sk-proj-AbCd", bounds: PixelRect(x: 24, y: 140, width: 140, height: 22)),
            OCRLine(index: 2, text: "Ef1234567890XyZwVu", bounds: PixelRect(x: 420, y: 142, width: 280, height: 22)),
            OCRLine(index: 3, text: "$ ssh root@10.0.4.12", bounds: PixelRect(x: 420, y: 100, width: 320, height: 22)),
            OCRLine(index: 4, text: "$ git status", bounds: PixelRect(x: 420, y: 180, width: 200, height: 22)),
        ]
        let multiColGraph = ScreenLayoutAnalyzer.analyze(
            ocrLines: multiColLines,
            visualDetections: [],
            imageSize: CGSize(width: 1000, height: 400),
            cropRect: PixelRect(x: 0, y: 0, width: 1000, height: 400)
        )
        #expect(multiColGraph.regions.count == 2)
        let crossRuleResult = RuleRedactionEngine().detect(in: multiColLines, config: .default, sceneGraph: multiColGraph)
        #expect(!crossRuleResult.matches.contains { $0.spans.count > 1 })

        // 5. 端到端验证 DefaultRedactionPipeline 关闭 AI 语义通道时仍由快速通道结构直驱命中 KV 密码与人名
        let pipeline = DefaultRedactionPipeline(
            ocrService: CountingOCRStub(lines: kvLines),
            visualDetector: EmptyVisualStub(),
            semanticEngine: nil
        )
        var fastSuggestions: [RedactionSuggestion] = []
        for try await event in pipeline.run(
            RedactionRequest(
                image: Self.makeSolidColorImage(size: CGSize(width: 900, height: 600), r: 1, g: 1, b: 1),
                cropRect: cropRect,
                config: RedactionConfig(enableSemanticAI: false)
            )
        ) {
            if case let .suggestions(items, .fast) = event {
                fastSuggestions.append(contentsOf: items)
            }
        }
        let fastCategories = Set(fastSuggestions.map(\.category))
        #expect(fastCategories.contains(.credential))
        #expect(fastCategories.contains(.personName))
        #expect(fastCategories.contains(.address))
    }

    // MARK: - 测试辅助工具

    private static func makeSolidColorImage(size: CGSize, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        return context.makeImage()!
    }

    private static func readRGBAPixels(from image: CGImage) -> [UInt8] {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { rawBuf in
            let context = CGContext(
                data: rawBuf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    private static func makeMockURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DecisionsMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }
}

// MARK: - 隔离测试桩

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    func get() -> Value { lock.withLock { value } }
}

private final class DecisionsMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlersByHost: [String: Handler] = [:]

    static func setHandler(forHost host: String, handler: @escaping Handler) {
        lock.withLock { handlersByHost[host] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { Self.handlersByHost[host] }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private struct InMemoryDecisionSecretStore: SecretStoring {
    let secret: String?
    func saveAPIKey(_ apiKey: String, account: String) throws {}
    func loadAPIKey(account: String) throws -> String? { secret }
    func deleteAPIKey(account: String) throws {}
}

private struct LegacyUnavailableReportingStub: ReportingSemanticRedactionEngine {
    let id: EngineID
    let reason: DegradeReason
    func detailedAvailability() async -> DetailedEngineAvailability { .unavailable(reason) }
    func availability() async -> EngineAvailability { .unavailable(reason: reason.localizedMessage) }
    func prewarm() async {}
    func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error> { AsyncThrowingStream { $0.finish() } }
    func analyzeWithEvents(_ input: SemanticInput) -> AsyncThrowingStream<SemanticEngineEvent, Error> { AsyncThrowingStream { $0.finish() } }
}

private struct StubDecisionEngine: SemanticDecisionEngine {
    let id: EngineID
    let status: DetailedEngineAvailability
    func detailedAvailability() async -> DetailedEngineAvailability { status }
    func prewarm() async {}
    func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error> { AsyncThrowingStream { $0.finish() } }
}

private actor CountingOCRStub: OCRService {
    let lines: [OCRLine]
    private(set) var calls = 0
    init(lines: [OCRLine]) { self.lines = lines }
    func recognize(in image: CGImage, cropRect: PixelRect, languages: [String], usesLanguageCorrection: Bool) async throws -> OCRResult {
        calls += 1
        return OCRResult(imageSize: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)), lines: lines)
    }
}

private struct EmptyVisualStub: VisualDetector {
    func detect(in image: CGImage, cropRect: PixelRect, config: RedactionConfig) async throws -> [VisualDetection] { [] }
}

private actor RecordingDecisionEngineStub: SemanticDecisionEngine {
    nonisolated let id: EngineID = .foundationModels
    private(set) var callCount = 0
    private(set) var receivedGraphs: [ScreenSceneGraph] = []

    func detailedAvailability() async -> DetailedEngineAvailability { .available }
    func prewarm() async {}

    nonisolated func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.record(input.sceneGraph)
                continuation.yield(.decisions([
                    NodeDecision(nodeID: CandidateNodeID("@T1.C2"), action: .redact, category: .financial, confidence: 1.0),
                ]))
                continuation.finish()
            }
        }
    }

    private func record(_ graph: ScreenSceneGraph) {
        callCount += 1
        receivedGraphs.append(graph)
    }
}
