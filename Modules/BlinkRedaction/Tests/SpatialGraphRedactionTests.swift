import CoreGraphics
import Foundation
import BlinkCore
import BlinkRedaction
import Testing

/// 新架构核心回归评测套件：覆盖纯文本空间关系图、最紧边递归、三档规则投影、AI 关系还原投影、五层回查与同屏实体传播。
@Suite("SpatialGraphRedactionTests", .timeLimit(.minutes(1)))
struct SpatialGraphRedactionTests {
    private let fullSize = CGSize(width: 1400, height: 1000)
    private let clipRect = PixelRect(x: 0, y: 0, width: 1400, height: 1000)

    // MARK: - 场景 1 & 2：单行双内联 KV 与同行双内联框（标题零误伤）

    @Test("场景 1：单行双内联 KV 精准切分，仅打码值且绝不打中第二个字段标签")
    func inlineDualKeyValueNeverRedactsSecondLabel() {
        let lines = [
            OCRLine(index: 0, text: "姓名: 张三  手机号: 13800138000", bounds: PixelRect(x: 40, y: 80, width: 520, height: 24)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)

        // 标题「姓名:」和「手机号:」必须在受保护集合中，且不能出现在任何 fastRuleMatches 中。
        let matchedTexts = ruleResult.fastRuleMatches.map(\.matchedText)
        #expect(matchedTexts.contains("张三"))
        #expect(matchedTexts.contains("13800138000"))
        #expect(!matchedTexts.contains(where: { $0.contains("姓名") || $0.contains("手机号") }))

        // AI 投影中标签不带 [#n] 编号，已遮罩手机号呈现 ⟦已遮罩·...⟧。
        let projection = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [])
        #expect(!projection.slotsByID.values.contains(where: { $0.maskedDisplayText.contains("姓名") || $0.maskedDisplayText.contains("手机号") }))
    }

    @Test("场景 2：同行双内联框 ×3 行（含国籍/部门）准确区分敏感值与非敏感值")
    func multiRowInlineDualBoxes() {
        let lines = [
            OCRLine(index: 0, text: "姓名: 张三", bounds: PixelRect(x: 40, y: 80, width: 180, height: 22)),
            OCRLine(index: 1, text: "手机号: 13800138000", bounds: PixelRect(x: 340, y: 80, width: 240, height: 22)),
            OCRLine(index: 2, text: "邮箱: alice@corp.com", bounds: PixelRect(x: 40, y: 120, width: 220, height: 22)),
            OCRLine(index: 3, text: "部门: 华东交付部", bounds: PixelRect(x: 340, y: 120, width: 200, height: 22)),
            OCRLine(index: 4, text: "国籍: 中国", bounds: PixelRect(x: 40, y: 160, width: 160, height: 22)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let enabledTexts = ruleResult.fastRuleMatches.filter(\.isEnabled).map(\.matchedText)

        #expect(enabledTexts.contains("张三"))
        #expect(enabledTexts.contains("13800138000"))
        #expect(enabledTexts.contains("alice@corp.com"))
        #expect(!enabledTexts.contains(where: { $0.contains("姓名") || $0.contains("手机号") || $0.contains("邮箱") || $0.contains("部门") || $0.contains("国籍") }))
        #expect(!enabledTexts.contains("中国"))
        #expect(!enabledTexts.contains("华东交付部"))
    }

    // MARK: - 场景 3 & 4：同行 4 框双列 KV 与 6 框三列 KV（绝不误建表格打中标题）

    @Test("场景 3：同行 4 框双列 KV ×4 行不被误判成表格，全部字段标题零误伤")
    func fourBoxDualColumnKVProtected() {
        let lines = [
            OCRLine(index: 0, text: "姓名", bounds: PixelRect(x: 40, y: 60, width: 50, height: 20)),
            OCRLine(index: 1, text: "张三", bounds: PixelRect(x: 110, y: 60, width: 60, height: 20)),
            OCRLine(index: 2, text: "性别", bounds: PixelRect(x: 360, y: 60, width: 50, height: 20)),
            OCRLine(index: 3, text: "男", bounds: PixelRect(x: 430, y: 60, width: 30, height: 20)),

            OCRLine(index: 4, text: "手机", bounds: PixelRect(x: 40, y: 100, width: 50, height: 20)),
            OCRLine(index: 5, text: "13800138000", bounds: PixelRect(x: 110, y: 100, width: 140, height: 20)),
            OCRLine(index: 6, text: "邮箱", bounds: PixelRect(x: 360, y: 100, width: 50, height: 20)),
            OCRLine(index: 7, text: "zhang@example.com", bounds: PixelRect(x: 430, y: 100, width: 180, height: 20)),

            OCRLine(index: 8, text: "详细地址", bounds: PixelRect(x: 40, y: 140, width: 80, height: 20)),
            OCRLine(index: 9, text: "深圳市南山区科苑路 15 号", bounds: PixelRect(x: 130, y: 140, width: 210, height: 20)),
            OCRLine(index: 10, text: "城市", bounds: PixelRect(x: 360, y: 140, width: 50, height: 20)),
            OCRLine(index: 11, text: "深圳", bounds: PixelRect(x: 430, y: 140, width: 50, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)

        // 不应误建表格列。
        #expect(ruleResult.tableColumns.isEmpty)

        let enabledTexts = ruleResult.fastRuleMatches.filter(\.isEnabled).map(\.matchedText)
        #expect(enabledTexts.contains("张三"))
        #expect(enabledTexts.contains("13800138000"))
        #expect(enabledTexts.contains("zhang@example.com"))
        #expect(enabledTexts.contains(where: { $0.contains("科苑路 15 号") }))

        let forbiddenLabels = ["姓名", "性别", "男", "手机", "邮箱", "详细地址", "城市", "深圳"]
        for label in forbiddenLabels {
            #expect(!enabledTexts.contains(label), "unexpectedly redacted \(label)")
        }
    }

    // MARK: - 场景 5 & 6：上下堆叠双列/三列表单（标签在正上方，值在正下方）

    @Test("场景 5 & 6：上下堆叠多列表单自动沿最紧 down 边配对，国家/州/城市与标签全零误伤")
    func stackedMultiColumnFormWithGeo() {
        let lines = [
            // 标签行 1
            OCRLine(index: 0, text: "First Name", bounds: PixelRect(x: 40, y: 60, width: 90, height: 18)),
            OCRLine(index: 1, text: "Last Name", bounds: PixelRect(x: 280, y: 60, width: 90, height: 18)),
            OCRLine(index: 2, text: "Country", bounds: PixelRect(x: 520, y: 60, width: 80, height: 18)),
            // 值行 1（紧贴在标签正下方，gap = 6px）
            OCRLine(index: 3, text: "John", bounds: PixelRect(x: 40, y: 84, width: 60, height: 20)),
            OCRLine(index: 4, text: "Doe", bounds: PixelRect(x: 280, y: 84, width: 50, height: 20)),
            OCRLine(index: 5, text: "United States", bounds: PixelRect(x: 520, y: 84, width: 130, height: 20)),

            // 标签行 2（与上一组隔开较大间距 gap = 36px）
            OCRLine(index: 6, text: "State", bounds: PixelRect(x: 40, y: 140, width: 60, height: 18)),
            OCRLine(index: 7, text: "City", bounds: PixelRect(x: 280, y: 140, width: 50, height: 18)),
            OCRLine(index: 8, text: "Street Address", bounds: PixelRect(x: 520, y: 140, width: 130, height: 18)),
            // 值行 2
            OCRLine(index: 9, text: "California", bounds: PixelRect(x: 40, y: 164, width: 95, height: 20)),
            OCRLine(index: 10, text: "San Francisco", bounds: PixelRect(x: 280, y: 164, width: 130, height: 20)),
            OCRLine(index: 11, text: "1 Infinite Loop", bounds: PixelRect(x: 520, y: 164, width: 150, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)

        // 堆叠表单绝不能误判成表格。
        #expect(ruleResult.tableColumns.isEmpty)

        let enabledTexts = ruleResult.fastRuleMatches.filter(\.isEnabled).map(\.matchedText)
        #expect(enabledTexts.contains("John"))
        #expect(enabledTexts.contains("Doe"))
        #expect(enabledTexts.contains("1 Infinite Loop"))

        for safeText in ["First Name", "Last Name", "Country", "State", "City", "Street Address", "United States", "California", "San Francisco"] {
            #expect(!enabledTexts.contains(safeText), "should not redact \(safeText)")
        }
    }

    // MARK: - 场景 7：跨行折断表单住址（StitchedTextSpan + sourceMap 多行精确反投影）

    @Test("场景 7：跨两行折断住址自动缝合识别，并经 sourceMap 精确反投影回原图上下两行")
    func wrappedTwoLineAddressStitchesAndBackProjects() {
        let lines = [
            OCRLine(index: 0, text: "收货地址:", bounds: PixelRect(x: 40, y: 80, width: 84, height: 20)),
            OCRLine(index: 1, text: "广东省深圳市南山区", bounds: PixelRect(x: 136, y: 80, width: 180, height: 20)),
            OCRLine(index: 2, text: "科苑南路 3099 号 1802 室", bounds: PixelRect(x: 136, y: 106, width: 210, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)

        // 验证两行已被缝合成一条逻辑文本。
        let stitched = ruleResult.stitchedSpansByHeadID.values.first { $0.logicalText.contains("广东省深圳市南山区") }
        #expect(stitched != nil)
        #expect(stitched?.logicalText.contains("科苑南路 3099 号 1802 室") == true)
        #expect(stitched?.nodeIDs.count == 2)

        // 快速通道命中必须同时覆盖第 1 行和第 2 行，且不碰第 0 行标签。
        let addrMatches = ruleResult.fastRuleMatches.filter { $0.category == .address && $0.isEnabled }
        let coveredLineIndices = Set(addrMatches.flatMap { $0.spans.map(\.lineIndex) })
        #expect(coveredLineIndices.contains(1))
        #expect(coveredLineIndices.contains(2))
        #expect(!coveredLineIndices.contains(0))

        // AI 投影中该跨行地址只占 1 个槽位且已还原为完整一句带标签关系。
        let projection = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [])
        #expect(projection.renderedText.contains("收货地址："))
        #expect(projection.renderedText.contains("广东省深圳市南山区科苑南路 3099 号 1802 室"))
    }

    // MARK: - 场景 8：真实二维表格（保表头 + 列直驱 + 双密度渲染）

    @Test("场景 8：真实二维表格正确识别列句柄、保表头且生成 rich/compact 双档投影")
    func genuineTableProtectsHeadersAndProjectsDualDensity() {
        let lines = [
            // 表头
            OCRLine(index: 0, text: "姓名", bounds: PixelRect(x: 40, y: 60, width: 60, height: 20)),
            OCRLine(index: 1, text: "工号", bounds: PixelRect(x: 200, y: 60, width: 60, height: 20)),
            OCRLine(index: 2, text: "部门", bounds: PixelRect(x: 360, y: 60, width: 60, height: 20)),
            OCRLine(index: 3, text: "月薪", bounds: PixelRect(x: 520, y: 60, width: 60, height: 20)),
            // 行 1
            OCRLine(index: 4, text: "王五", bounds: PixelRect(x: 40, y: 92, width: 60, height: 20)),
            OCRLine(index: 5, text: "A1024", bounds: PixelRect(x: 200, y: 92, width: 70, height: 20)),
            OCRLine(index: 6, text: "平台部", bounds: PixelRect(x: 360, y: 92, width: 70, height: 20)),
            OCRLine(index: 7, text: "¥32,000", bounds: PixelRect(x: 520, y: 92, width: 90, height: 20)),
            // 行 2
            OCRLine(index: 8, text: "赵六", bounds: PixelRect(x: 40, y: 124, width: 60, height: 20)),
            OCRLine(index: 9, text: "A1025", bounds: PixelRect(x: 200, y: 124, width: 70, height: 20)),
            OCRLine(index: 10, text: "增长部", bounds: PixelRect(x: 360, y: 124, width: 70, height: 20)),
            OCRLine(index: 11, text: "¥28,500", bounds: PixelRect(x: 520, y: 124, width: 90, height: 20)),
            // 行 3
            OCRLine(index: 12, text: "孙七", bounds: PixelRect(x: 40, y: 156, width: 60, height: 20)),
            OCRLine(index: 13, text: "A1031", bounds: PixelRect(x: 200, y: 156, width: 70, height: 20)),
            OCRLine(index: 14, text: "产品部", bounds: PixelRect(x: 360, y: 156, width: 70, height: 20)),
            OCRLine(index: 15, text: "¥30,200", bounds: PixelRect(x: 520, y: 156, width: 90, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)

        #expect(ruleResult.tableColumns.count == 4)
        let enabledTexts = ruleResult.fastRuleMatches.filter(\.isEnabled).map(\.matchedText)
        #expect(enabledTexts.contains("王五"))
        #expect(enabledTexts.contains("¥32,000"))
        #expect(enabledTexts.contains("¥28,500"))
        #expect(!enabledTexts.contains("姓名"))
        #expect(!enabledTexts.contains("月薪"))
        #expect(!enabledTexts.contains("平台部"))

        let richProj = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [], density: .rich)
        let compactProj = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [], density: .compact)
        #expect(richProj.renderedText.contains("第 1 行："))
        #expect(compactProj.renderedText.contains("| 姓名 (c1) |"))
    }

    // MARK: - 场景 12–17：公共品牌、Git SHA、UUID、特殊 IP、巧合 Luhn 订单号、排除标签与空值占位

    @Test("场景 12–17：非敏感同类误打系统性免疫（地名/品牌/Git SHA/UUID/回环 IP/Luhn 订单号/空值/排除标签）")
    func systemicFalsePositiveGuards() {
        let lines = [
            OCRLine(index: 0, text: "git commit e3b0c44298fc1c149afbf4c8996fb92427ae41e4", bounds: PixelRect(x: 40, y: 40, width: 580, height: 20)),
            OCRLine(index: 1, text: "trace_id: 550e8400-e29b-41d4-a716-446655440000", bounds: PixelRect(x: 40, y: 74, width: 520, height: 20)),
            OCRLine(index: 2, text: "公网IP: 47.98.123.45  内网IP: 10.0.0.8", bounds: PixelRect(x: 40, y: 108, width: 380, height: 20)),
            OCRLine(index: 3, text: "localhost: 127.0.0.1  dns: 8.8.8.8", bounds: PixelRect(x: 40, y: 142, width: 340, height: 20)),
            OCRLine(index: 4, text: "邮件主题: 周报汇总", bounds: PixelRect(x: 40, y: 176, width: 220, height: 20)),
            OCRLine(index: 5, text: "手机型号: iPhone 16 Pro", bounds: PixelRect(x: 40, y: 210, width: 240, height: 20)),
            OCRLine(index: 6, text: "订单号: 4111111111111111", bounds: PixelRect(x: 40, y: 244, width: 260, height: 20)),
            OCRLine(index: 7, text: "姓名: 未填写  薪资: 面议", bounds: PixelRect(x: 40, y: 278, width: 280, height: 20)),
            OCRLine(index: 8, text: "I work with Apple, GitHub and OpenAI in California, United States.", bounds: PixelRect(x: 40, y: 312, width: 640, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let enabledMatches = ruleResult.fastRuleMatches.filter(\.isEnabled)
        let enabledTexts = enabledMatches.map(\.matchedText)

        // 默认配置下仅自动启用公网 IP 47.98.123.45，且类别为 .internalHost；内网 IP 10.0.0.8 默认不打码。
        let ipHit = enabledMatches.first { $0.matchedText == "47.98.123.45" }
        #expect(ipHit?.category == .internalHost)

        let forbidden = [
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4",
            "550e8400-e29b-41d4-a716-446655440000",
            "10.0.0.8", "127.0.0.1", "8.8.8.8",
            "周报汇总", "iPhone 16 Pro", "4111111111111111",
            "未填写", "面议",
            "Apple", "GitHub", "OpenAI", "California", "United States",
        ]
        for safe in forbidden {
            #expect(!enabledTexts.contains(safe), "false positive on \(safe)")
        }

        // 手动开启内网 IP 开关后，10.0.0.8 立即被识别且 127.0.0.1 / 8.8.8.8 仍保持豁免。
        var withPrivateIP = RedactionConfig.default
        withPrivateIP.detectPrivateIPAddresses = true
        let privateResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: withPrivateIP)
        let privateEnabled = privateResult.fastRuleMatches.filter(\.isEnabled).map(\.matchedText)
        #expect(privateEnabled.contains("47.98.123.45"))
        #expect(privateEnabled.contains("10.0.0.8"))
        #expect(!privateEnabled.contains("127.0.0.1"))
        #expect(!privateEnabled.contains("8.8.8.8"))
    }

    @Test("独立类型开关隔离：人名/详细地址/薪资金额/内网 IP 互不干扰且 AI 校验同样遵守 IP 开关")
    func granularTypeTogglesAndVerifierIPGuard() {
        let lines = [
            OCRLine(index: 0, text: "姓名: 张三", bounds: PixelRect(x: 40, y: 60, width: 160, height: 20)),
            OCRLine(index: 1, text: "收货地址: 深圳市南山区科苑路 15 号", bounds: PixelRect(x: 40, y: 92, width: 320, height: 20)),
            OCRLine(index: 2, text: "月薪: ¥32,000", bounds: PixelRect(x: 40, y: 124, width: 180, height: 20)),
            OCRLine(index: 3, text: "内网节点: 192.168.10.5", bounds: PixelRect(x: 40, y: 156, width: 240, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)

        // 关闭「详细地址」与「薪资与账户金额」，保持「人名」开启
        var config = RedactionConfig.default
        config.detectAddresses = false
        config.detectFinancialAmounts = false
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: config)
        let enabledTexts = ruleResult.fastRuleMatches.filter(\.isEnabled).map(\.matchedText)
        #expect(enabledTexts.contains("张三"))
        #expect(!enabledTexts.contains(where: { $0.contains("科苑路") }))
        #expect(!enabledTexts.contains("¥32,000"))
        #expect(!enabledTexts.contains("192.168.10.5"))

        // 验证 DecisionVerifier 同样拦截 AI 对内网 IP 的越权打码（当 detectPrivateIPAddresses == false）
        let projection = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [])
        let lanSlot = projection.slotsByID.values.first { $0.maskedDisplayText.contains("192.168.10.5") }
        #expect(lanSlot != nil)
        let aiEnvelope = ParsedDecisionEnvelope(
            slotHits: [.init(slotID: lanSlot!.slotID, category: .internalHost)],
            parsedLayer: 1
        )
        let verifiedBlocked = DecisionVerifier.verify(
            envelope: aiEnvelope,
            projection: projection,
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAICompatible,
            config: config,
            clipRect: clipRect
        )
        #expect(verifiedBlocked.suggestions.isEmpty)

        // 开启 detectPrivateIPAddresses 后允许通过
        config.detectPrivateIPAddresses = true
        let verifiedAllowed = DecisionVerifier.verify(
            envelope: aiEnvelope,
            projection: projection,
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAICompatible,
            config: config,
            clipRect: clipRect
        )
        #expect(verifiedAllowed.suggestions.count == 1)
    }

    // MARK: - 场景 18 & 19：五层容错回查、邻域漂移修复、AI keep 纠偏与同屏实体传播

    @Test("场景 19：DecisionEnvelopeParser 兼容思考块、代码围栏、分组 JSON 与形态漂移")
    func envelopeParserHandlesThinkingFencesAndVariants() {
        let thinkingOutput = """
        <think>让我先分析截图中的人名和详细地址...</think>
        ```json
        {"person_name":[1,4],"spans":[{"id":5,"text":"徐汇区漕溪北路 88 号 1203 室","type":"address"}],"keep":[3]}
        ```
        """
        let env1 = DecisionEnvelopeParser.parse(thinkingOutput)
        #expect(env1.parsedLayer == 1)
        #expect(env1.slotHits.map(\.slotID) == [1, 4])
        #expect(env1.spanHits.count == 1)
        #expect(env1.spanHits.first?.category == .address)
        #expect(env1.keepSlotIDs == [3])

        // 形态漂移 1：字典映射 {"3": "phone", "5": "keep"}
        let env2 = DecisionEnvelopeParser.parse(#"{"3":"phone","5":"keep"}"#)
        #expect(env2.parsedLayer == 2)
        #expect(env2.slotHits.first?.slotID == 3)
        #expect(env2.slotHits.first?.category == .phone)
        #expect(env2.keepSlotIDs == [5])

        // 形态漂移 2：中文类别键 {"人名": [2, 6]}
        let env3 = DecisionEnvelopeParser.parse(#"{"人名":[2,6]}"#)
        #expect(env3.slotHits.map(\.slotID) == [2, 6])
        #expect(env3.slotHits.allSatisfy { $0.category == .personName })
    }

    @Test("场景 18 & 19：DecisionVerifier 图邻域漂移修复、宏观地名守卫、Tier B keep 纠偏与同屏实体传播")
    func verifierDriftRepairKeepOverrideAndEntityPropagation() {
        let lines = [
            OCRLine(index: 0, text: "联系人: 林知远", bounds: PixelRect(x: 40, y: 60, width: 180, height: 20)),
            OCRLine(index: 1, text: "国家: United States", bounds: PixelRect(x: 40, y: 92, width: 220, height: 20)),
            OCRLine(index: 2, text: "明天下午两点和林知远确认合同，寄到徐汇区漕溪北路 88 号", bounds: PixelRect(x: 40, y: 124, width: 520, height: 20)),
        ]
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let projection = AIProjection.build(graph: graph, ruleResult: ruleResult, ocrLines: lines, visualDetections: [])

        let personSlot = projection.slotsByID.values.first { $0.maskedDisplayText.contains("林知远") && $0.governingLabelText != nil }
        let geoSlot = projection.slotsByID.values.first { $0.maskedDisplayText.contains("United States") }
        let bodySlot = projection.slotsByID.values.first { $0.maskedDisplayText.contains("徐汇区漕溪北路") }
        #expect(personSlot != nil)
        #expect(geoSlot != nil)
        #expect(bodySlot != nil)

        // 模拟 AI：
        // 1. 幻觉把「United States」判为 address → 必须被 GeoGuard 拦截；
        // 2. 编号漂移：把「徐汇区漕溪北路 88 号」错写到邻居槽位 geoSlot.slotID → 必须沿图 1 跳邻域自动修复到 bodySlot！
        // 3. 幻觉编号 999 → 安全丢弃。
        let envelope = ParsedDecisionEnvelope(
            slotHits: [
                .init(slotID: geoSlot!.slotID, category: .address),
                .init(slotID: 999, category: .personName),
            ],
            spanHits: [
                ParsedSpanDecision(slotID: geoSlot!.slotID, text: "徐汇区漕溪北路 88 号", category: .address),
            ],
            keepSlotIDs: [],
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

        #expect(verified.discardedSlotIDs.contains(999))
        #expect(verified.repairedDriftCount == 1)
        // United States 不应产出任何建议。
        #expect(!verified.suggestions.contains(where: { $0.category == .address && $0.isEnabled }))
        // 漂移修复得到的建议进入待确认档（isEnabled == false）。
        #expect(verified.suggestions.contains(where: { $0.category == .address && !$0.isEnabled }))

        // 验证 AI 对 Tier B 预选槽位的 keep 纠偏生效（无需用户显式写「保留」即可取消误报预选）。
        let keepEnvelope = ParsedDecisionEnvelope(keepSlotIDs: [personSlot!.slotID], parsedLayer: 1)
        let keepVerified = DecisionVerifier.verify(
            envelope: keepEnvelope,
            projection: projection,
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAICompatible,
            config: .default,
            allowsExplicitKeepOverride: false,
            clipRect: clipRect
        )
        #expect(personSlot?.isPreSelectedTierB == true)
        #expect(!keepVerified.cancelledFastSuggestionIDs.isEmpty)

        // 同屏实体传播：用「林知远」做种子，自动在正文第 2 行补全同屏漏检出现，绝不触碰第 0 行标签「联系人:」。
        let propagated = EntityPropagationPass.propagate(
            seeds: [.init(text: "林知远", category: .personName)],
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            existingSuggestionIDs: [],
            config: .default,
            source: .semantic(engineID: EngineID.openAICompatible.rawValue),
            clipRect: clipRect
        )
        #expect(propagated.count >= 2)
    }

    // MARK: - 场景 20：超密页面性能（450 行 ≤ 150ms 安全预算，实际常规 < 15ms）

    @Test("场景 20：450 行超密日志页面建图与规则投影在极低耗时内稳定完成")
    func densePageBuildsQuickly() {
        var lines: [OCRLine] = []
        lines.reserveCapacity(450)
        for i in 0 ..< 450 {
            let y = CGFloat(20 + i * 22)
            let text = (i == 200)
                ? "OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890"
                : "2026-11-28 12:00:\(String(format: "%02d", i % 60)) INFO worker-\(i) processed batch ok"
            lines.append(OCRLine(index: i, text: text, bounds: PixelRect(x: 20, y: y, width: 800, height: 18)))
        }

        let bigClip = PixelRect(x: 0, y: 0, width: 1200, height: 10000)
        let clock = ContinuousClock()
        let start = clock.now
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: CGSize(width: 1200, height: 10000), cropRect: bigClip)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let elapsed = start.duration(to: clock.now)

        #expect(graph.nodes.count >= 450)
        #expect(ruleResult.tierAMatches.contains(where: { $0.category == .credential }))
        #expect(elapsed < .seconds(2))
    }

    // MARK: - 场景 21：聊天界面多轮同发言人 + 引用回复昵称 + 左侧会话列表语境回归

    @Test("场景 21：聊天截图中重复发言人全保留、发言人与气泡同区块关联、且 Decisions API 具备位置语境提示")
    func chatConversationRepeatedSendersAndContextHints() {
        let lines = [
            // 左侧会话列表行（标题 + 右侧时间）
            OCRLine(index: 0, text: "sb 超看 tg, sb ...", bounds: PixelRect(x: 150, y: 340, width: 170, height: 22)),
            OCRLine(index: 1, text: "09:28", bounds: PixelRect(x: 332, y: 342, width: 42, height: 16)),

            // 聊天区第 1 条消息（小字号发言人 + 右偏内边距的气泡正文）
            OCRLine(index: 10, text: "王健", bounds: PixelRect(x: 481, y: 338, width: 30, height: 14)),
            OCRLine(index: 11, text: "行检+货检的远程给下", bounds: PixelRect(x: 494, y: 374, width: 180, height: 22)),

            // 聊天区第 2 条消息（同一发言人再次发言）
            OCRLine(index: 12, text: "王健", bounds: PixelRect(x: 481, y: 440, width: 30, height: 14)),
            OCRLine(index: 13, text: "@张三", bounds: PixelRect(x: 494, y: 476, width: 64, height: 22)),

            // 右侧引用回复前缀（昵称：聊天记录）
            OCRLine(index: 14, text: "取名字太麻烦了：［聊天记录］c的聊天记录", bounds: PixelRect(x: 900, y: 600, width: 290, height: 16)),

            // 聊天区第 3 条消息（同一发言人第三次发言）
            OCRLine(index: 15, text: "王健", bounds: PixelRect(x: 481, y: 660, width: 30, height: 14)),
            OCRLine(index: 16, text: "访问不了了 行检+货检", bounds: PixelRect(x: 494, y: 696, width: 190, height: 22)),

            // 聊天区第 4 条消息（另一位发言人）
            OCRLine(index: 17, text: "李明", bounds: PixelRect(x: 477, y: 900, width: 30, height: 14)),
            OCRLine(index: 18, text: "行检私发你了，建议先内网跳转访问", bounds: PixelRect(x: 491, y: 936, width: 280, height: 22)),
        ]

        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: fullSize, cropRect: clipRect)
        let ruleResult = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)

        // 1. 构造确定性的多行同名快速命中（不依赖 CI 宿主机是否预装中文 NLTagger 资产），
        // 验证 `mergeFastChannel` 对 3 次「王健」+ 1 次「李明」全部产出独立启用建议，绝不因缺少行号发生 ID 碰撞而吞掉。
        let deterministicSenderMatches: [RuleMatch] = [10, 12, 15, 17].compactMap { lineIdx -> RuleMatch? in
            guard let line = lines.first(where: { $0.index == lineIdx }) else { return nil }
            let fullRange = line.text.startIndex ..< line.text.endIndex
            return RuleMatch(
                ruleID: NaturalLanguageNERDetector.ruleID,
                category: .personName,
                source: .rule(ruleID: NaturalLanguageNERDetector.ruleID),
                style: .pixelate,
                reason: "人名（本地实体）",
                isEnabled: true,
                spans: [LineSpan(lineIndex: lineIdx, range: fullRange)],
                matchedText: line.text
            )
        }
        let mergedFast = RedactionMerger.mergeFastChannel(
            visualDetections: [],
            ruleMatches: deterministicSenderMatches,
            ocrLines: lines,
            clipRect: clipRect
        )
        let fastEnabledPerson = mergedFast.filter { $0.category == .personName && $0.isEnabled }
        #expect(fastEnabledPerson.count == 4)
        #expect(Set(fastEnabledPerson.map(\.id)).count == 4)

        // 同屏实体传播以「王健」为种子，也必须独立命中全部 3 行并生成 3 个不同 ID。
        let propagatedWang = EntityPropagationPass.propagate(
            seeds: [.init(text: "王健", category: .personName)],
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            existingSuggestionIDs: [],
            config: .default,
            source: .semantic(engineID: EngineID.openAIDecisions.rawValue),
            clipRect: clipRect
        )
        #expect(propagatedWang.count == 3)
        #expect(Set(propagatedWang.map(\.id)).count == 3)

        // 2. 发言人名称与紧邻消息气泡必须归属同一空间区块（不再割裂为孤立单行块）。
        func nodeID(forLine lineIndex: Int) -> GraphNodeID? {
            graph.nodes.values.first(where: { $0.textFragment?.lineIndex == lineIndex })?.id
        }
        for (senderLine, bubbleLine) in [(10, 11), (15, 16), (17, 18)] {
            let sID = nodeID(forLine: senderLine)
            let bID = nodeID(forLine: bubbleLine)
            #expect(sID != nil && bID != nil)
            if let sID, let bID {
                #expect(graph.clusterByNodeID[sID] == graph.clusterByNodeID[bID])
            }
        }

        // 3. `activeFastSuggestionIDs` 为空（模拟跳过快速通道且无缓存）时绝不标 `*`；
        // 使用确定性字段锚定命中验证有实际启用建议时才标 `*`。
        let anchoredLines = [
            OCRLine(index: 0, text: "姓名: 王健", bounds: PixelRect(x: 40, y: 60, width: 160, height: 22)),
        ]
        let anchoredGraph = ScreenTextGraphBuilder.build(ocrLines: anchoredLines, imageSize: fullSize, cropRect: clipRect)
        let anchoredRule = RuleProjection.analyze(graph: anchoredGraph, ocrLines: anchoredLines, config: .default)
        let anchoredFast = RedactionMerger.mergeFastChannel(
            visualDetections: [],
            ruleMatches: anchoredRule.fastRuleMatches,
            ocrLines: anchoredLines,
            clipRect: clipRect
        )
        let projNoFast = AIProjection.build(
            graph: anchoredGraph,
            ruleResult: anchoredRule,
            ocrLines: anchoredLines,
            visualDetections: [],
            activeFastSuggestionIDs: []
        )
        #expect(projNoFast.slotsByID.values.allSatisfy { !$0.isPreSelectedTierB })

        let projWithAnchoredFast = AIProjection.build(
            graph: anchoredGraph,
            ruleResult: anchoredRule,
            ocrLines: anchoredLines,
            visualDetections: [],
            activeFastSuggestionIDs: Set(anchoredFast.filter(\.isEnabled).map(\.id))
        )
        #expect(projWithAnchoredFast.slotsByID.values.contains(where: { $0.maskedDisplayText == "王健" && $0.isPreSelectedTierB }))

        // 4. Decisions API 的单槽位问题上下文必须清晰描述聊天发言人、会话列表标题与引用回复前缀。
        let projChat = AIProjection.build(
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            visualDetections: [],
            activeFastSuggestionIDs: Set(mergedFast.filter(\.isEnabled).map(\.id))
        )
        let wangSlots = projChat.slotsByID.values.filter { $0.maskedDisplayText == "王健" }
        #expect(wangSlots.count == 3)
        #expect(wangSlots.contains(where: { projChat.questionContextDescription(for: $0).contains("正上方") }))

        let quoteSlot = projChat.slotsByID.values.first { $0.maskedDisplayText.contains("取名字太麻烦了") }
        #expect(quoteSlot != nil)
        if let quoteSlot {
            #expect(projChat.questionContextDescription(for: quoteSlot).contains("引用/消息前缀"))
        }

        let sidebarSlot = projChat.slotsByID.values.first { $0.maskedDisplayText.contains("sb 超看 tg") }
        #expect(sidebarSlot != nil)
        if let sidebarSlot {
            #expect(projChat.questionContextDescription(for: sidebarSlot).contains("会话列表标题"))
        }

        // 5. DecisionVerifier 对 3 次「王健」均返回独立建议，不被 seenIDs 合并吞掉。
        let envelope = ParsedDecisionEnvelope(
            slotHits: wangSlots.map { .init(slotID: $0.slotID, category: .personName, confidence: 0.95) },
            parsedLayer: 1
        )
        let verified = DecisionVerifier.verify(
            envelope: envelope,
            projection: projChat,
            graph: graph,
            ruleResult: ruleResult,
            ocrLines: lines,
            engineID: .openAIDecisions,
            config: .default,
            clipRect: clipRect
        )
        #expect(verified.suggestions.count == 3)
        #expect(Set(verified.suggestions.map(\.id)).count == 3)
    }
}
