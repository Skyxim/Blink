import CoreGraphics
import Foundation
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("坐标反查、高敏占位与合并去重测试", .timeLimit(.minutes(1)))
struct RedactionLocatorAndMergerTests {
    @Test("高敏占位预处理仅替换高敏凭证并保留中低敏原文")
    func placeholderPreprocessorMasksHighSensitivityOnly() {
        let lines = [
            OCRLine(index: 0, text: "OPENAI_KEY=sk-proj-AbCdEf1234567890XyZ", bounds: PixelRect(x: 0, y: 0, width: 400, height: 24)),
            OCRLine(index: 1, text: "联系张三 13812345678", bounds: PixelRect(x: 0, y: 30, width: 300, height: 24)),
        ]
        let ruleResult = RuleRedactionEngine().detect(in: lines, config: .default)
        let preprocessed = PlaceholderPreprocessor.preprocess(ocrLines: lines, ruleMatches: ruleResult.matches)

        #expect(preprocessed.replacedCount == 1)
        #expect(preprocessed.lines[0].text == "OPENAI_KEY=⟦R1⟧")
        #expect(preprocessed.lines[1].text == "联系张三 13812345678")
        #expect(preprocessed.placeholderMap["⟦R1⟧"] == "sk-proj-AbCdEf1234567890XyZ")
        #expect(PlaceholderPreprocessor.stripPlaceholders(from: "⟦R1⟧").isEmpty)
        #expect(PlaceholderPreprocessor.stripPlaceholders(from: "前缀 ⟦R1⟧ 后缀") == "前缀  后缀")
    }

    @Test("Locator 支持精确多处命中、全半角与去空白归一化映射、相邻行回退、占位剔除与未定位计数")
    func locatorFullPipeline() {
        let lines = [
            OCRLine(index: 0, text: "张三给张三发送了机密文件", bounds: PixelRect(x: 100, y: 100, width: 240, height: 24)),
            OCRLine(index: 1, text: "客户公司：Ａｃ ｍｅ  Ｃｏｒｐ 内部项目", bounds: PixelRect(x: 100, y: 140, width: 360, height: 24)),
            OCRLine(index: 2, text: "收货地址：上海市浦东新区世纪大道 100 号", bounds: PixelRect(x: 100, y: 180, width: 420, height: 24)),
        ]

        let findings = [
            // 1. 精确多处命中
            SemanticFinding(lineIndex: 0, exactText: "张三", category: .personName, reason: "真实姓名"),
            // 2. 归一化命中（全半角 + 大小写 + 去空白）
            SemanticFinding(lineIndex: 1, exactText: "acme corp", category: .organization, reason: "客户公司"),
            // 3. 行号偏移 1 行 -> 相邻 +1 行回退命中
            SemanticFinding(lineIndex: 1, exactText: "上海市浦东新区世纪大道 100 号", category: .address, reason: "详细地址"),
            // 4. 仅含占位符 -> 静默丢弃，不计入 unlocatedCount
            SemanticFinding(lineIndex: 0, exactText: "⟦R1⟧", category: .credential, reason: "占位符"),
            // 5. 完全不存在的幻觉文本 -> 计入 unlocatedCount
            SemanticFinding(lineIndex: 2, exactText: "不存在的虚构内容", category: .custom, reason: "测试幻觉"),
            // 6. 越界行号 -> 计入 unlocatedCount
            SemanticFinding(lineIndex: 99, exactText: "张三", category: .personName, reason: "越界行号"),
        ]

        let result = RedactionLocator.locate(findings: findings, in: lines)
        #expect(result.located.count == 3)
        #expect(result.unlocatedCount == 2)

        // 1. 验证多处命中（“张三”出现 2 次）
        let personHit = result.located[0]
        #expect(personHit.matches.count == 2)
        #expect(personHit.matches[0].regions[0].rect.minX < personHit.matches[1].regions[0].rect.minX)

        // 2. 验证归一化回溯到原始字符范围
        let orgHit = result.located[1]
        #expect(orgHit.matches.count == 1)
        let matchedOrgSlice = String(lines[1].text[orgHit.matches[0].range])
        #expect(matchedOrgSlice == "Ａｃ ｍｅ  Ｃｏｒｐ")

        // 3. 验证相邻行回退命中 lineIndex == 2
        let addrHit = result.located[2]
        #expect(addrHit.matches.count == 1)
        #expect(addrHit.matches[0].lineIndex == 2)
    }

    @Test("Merger 同行重叠合并高敏优先、文本外扩 15% 并裁剪到选区边界")
    func mergerOverlappingTextAndExpansion() {
        let lineText = "secret sk-proj-AbCdEf1234567890XyZ"
        let clipRect = PixelRect(x: 100, y: 100, width: 300, height: 50)
        let r1 = lineText.range(of: "sk-proj-AbCdEf1234567890XyZ")!
        let r2 = lineText.range(of: "sk-proj-AbCdEf")!

        let lowCandidate = TextMergeCandidate(
            lineIndex: 0,
            lineText: lineText,
            range: r2,
            regions: [PixelRect(x: 102, y: 102, width: 120, height: 20)],
            lineHeight: 20,
            category: .custom,
            source: .semantic(engineID: EngineID.foundationModels.rawValue),
            style: .pixelate,
            reason: "语义猜测",
            isEnabled: true
        )
        let highCandidate = TextMergeCandidate(
            lineIndex: 0,
            lineText: lineText,
            range: r1,
            regions: [PixelRect(x: 102, y: 102, width: 220, height: 20)],
            lineHeight: 20,
            category: .credential,
            source: .rule(ruleID: "credential.known-prefix"),
            style: .solidBlock,
            reason: "疑似密钥",
            isEnabled: true
        )

        let merged = RedactionMerger.mergeTextCandidates([lowCandidate, highCandidate], clipRect: clipRect)
        #expect(merged.count == 1)
        #expect(merged[0].category == .credential)
        #expect(merged[0].style == .solidBlock)

        // 原框 (102, 102, 220, 20)，按行高 20 的 15%（3px）外扩后应为 (99, 99, 226, 26)，裁剪至 clipRect (100, 100, 300, 50) -> (100, 100, 225, 25)。
        let rect = merged[0].regions[0].rect
        #expect(rect.minX == 100)
        #expect(rect.minY == 100)
        #expect(rect.maxX == 325)
        #expect(rect.maxY == 125)
    }

    @Test("Merger 视觉检测 IoU ≥ 0.5 合并与 IoU < 0.5 保留独立")
    func mergerVisualIoU() {
        let clipRect = PixelRect(x: 0, y: 0, width: 500, height: 500)
        let faceA = VisualDetection(
            category: .face,
            source: .face,
            style: .gaussianBlur,
            region: PixelRect(x: 50, y: 50, width: 100, height: 100),
            reason: "人脸 A"
        )
        let faceB = VisualDetection(
            category: .face,
            source: .face,
            style: .gaussianBlur,
            region: PixelRect(x: 60, y: 55, width: 100, height: 100),
            reason: "人脸 B"
        )
        let farBarcode = VisualDetection(
            category: .barcode,
            source: .barcode,
            style: .solidBlock,
            region: PixelRect(x: 300, y: 300, width: 80, height: 80),
            reason: "二维码"
        )

        #expect(RedactionMerger.iou(faceA.region, faceB.region) >= 0.5)
        #expect(RedactionMerger.iou(faceA.region, farBarcode.region) == 0)

        let merged = RedactionMerger.mergeVisualDetections([faceA, faceB, farBarcode], clipRect: clipRect)
        #expect(merged.count == 2)
        let faceSuggestion = merged.first { $0.category == .face }
        #expect(faceSuggestion?.regions.first == PixelRect(x: 50, y: 50, width: 110, height: 105))
    }

    @Test("稳定 SuggestionID 在重跑间保持一致并保留用户手动开关覆盖")
    func stableSuggestionIDAndManualOverrides() {
        let text = "手机号：13812345678"
        let range = text.range(of: "13812345678")!
        let id1 = RedactionMerger.stableTextID(category: .phone, lineText: text, range: range)
        let id2 = RedactionMerger.stableTextID(category: .phone, lineText: text, range: range)
        let differentID = RedactionMerger.stableTextID(category: .email, lineText: text, range: range)

        #expect(id1 == id2)
        #expect(id1 != differentID)

        // 相同行文本出现在不同 OCR 行（例如聊天中同一发言人多次发言）必须派生独立稳定 ID，防止合并去重吞掉后续行。
        let sender = "王健"
        let senderRange = sender.startIndex ..< sender.endIndex
        let line10ID = RedactionMerger.stableTextID(category: .personName, lineIndex: 10, lineText: sender, range: senderRange)
        let line10Again = RedactionMerger.stableTextID(category: .personName, lineIndex: 10, lineText: sender, range: senderRange)
        let line12ID = RedactionMerger.stableTextID(category: .personName, lineIndex: 12, lineText: sender, range: senderRange)
        let line14ID = RedactionMerger.stableTextID(category: .personName, lineIndex: 14, lineText: sender, range: senderRange)
        #expect(line10ID == line10Again)
        #expect(Set([line10ID, line12ID, line14ID]).count == 3)

        let visID1 = RedactionMerger.stableVisualID(category: .face, region: PixelRect(x: 101, y: 201, width: 80, height: 80))
        let visID2 = RedactionMerger.stableVisualID(category: .face, region: PixelRect(x: 102, y: 202, width: 81, height: 79))
        #expect(visID1 == visID2)

        let suggestion = RedactionSuggestion(
            id: id1,
            regions: [PixelRect(x: 10, y: 10, width: 100, height: 20)],
            category: .phone,
            source: .rule(ruleID: "phone.mobile"),
            style: .pixelate,
            isEnabled: true
        )
        let restored = RedactionMerger.applyingManualOverrides([suggestion], overrides: [id1: false])
        #expect(restored[0].isEnabled == false)
    }

    @Test("语义分块器支持块间重叠 1 行与超长单行拆分并保留行号")
    func semanticChunkerAndPromptBuilder() {
        let lines = (0 ..< 10).map { NumberedLine(index: $0, text: "line \($0) content with sensitive details 1234567890") }
        let chunks = SemanticChunker.makeChunks(lines: lines, maxTokensPerChunk: 90, overlapLines: 1)
        #expect(chunks.count >= 2)
        if chunks.count >= 2 {
            // 相邻块重叠 1 行。
            #expect(chunks[0].last?.index == chunks[1].first?.index)
        }

        let oversizedLine = NumberedLine(index: 42, text: String(repeating: "LogPayloadValue12345", count: 40))
        let splitChunks = SemanticChunker.makeChunks(lines: [oversizedLine], maxTokensPerChunk: 80, overlapLines: 1)
        #expect(splitChunks.count >= 2)
        for chunk in splitChunks {
            for item in chunk {
                #expect(item.index == 42)
            }
        }

        // 验证 Prompt 组装中临时指令仅进入任务正文，不覆盖固定 instructions。
        let prompt = SemanticPromptBuilder.build(preset: BuiltInPromptPresets.developer, customDirective: "隐藏客户公司名")
        #expect(prompt.instructions.contains("exactText"))
        #expect(!prompt.instructions.contains("隐藏客户公司名"))
        let chunkPrompt = SemanticPromptBuilder.formatChunkPrompt(prompt: prompt, lines: [NumberedLine(index: 0, text: "Acme Corp")])
        #expect(chunkPrompt.contains("额外要求"))
        #expect(chunkPrompt.contains("隐藏客户公司名"))
        #expect(chunkPrompt.contains("[0] Acme Corp"))
    }

    @Test("RedactionConfig.resolvedStyle 正确支持全局统一风格与分类风格两种模式")
    func redactionConfigResolvedStyleModes() {
        // 1. 统一风格模式（默认开启）：所有类别一律返回 defaultTextRedactionStyle。
        for style in [RedactionStyle.pixelate, .gaussianBlur, .solidBlock] {
            let unified = RedactionConfig(defaultTextRedactionStyle: style, unifyRedactionStyle: true)
            for category in SensitiveCategory.allCases {
                #expect(unified.resolvedStyle(for: category) == style)
            }
        }

        // 2. 分类风格模式（unifyRedactionStyle = false）：人脸模糊、高敏与二维码纯色块、其余用默认样式。
        let categorized = RedactionConfig(defaultTextRedactionStyle: .pixelate, unifyRedactionStyle: false)
        #expect(categorized.resolvedStyle(for: .face) == .gaussianBlur)
        #expect(categorized.resolvedStyle(for: .barcode) == .solidBlock)
        #expect(categorized.resolvedStyle(for: .credential) == .solidBlock)
        #expect(categorized.resolvedStyle(for: .idNumber) == .solidBlock)
        #expect(categorized.resolvedStyle(for: .financial) == .solidBlock)
        #expect(categorized.resolvedStyle(for: .personName) == .pixelate)
        #expect(categorized.resolvedStyle(for: .phone) == .pixelate)
        #expect(categorized.resolvedStyle(for: .email) == .pixelate)
        #expect(categorized.resolvedStyle(for: .address) == .pixelate)
        #expect(categorized.resolvedStyle(for: .internalHost) == .pixelate)
        #expect(categorized.resolvedStyle(for: .organization) == .pixelate)
        #expect(categorized.resolvedStyle(for: .custom) == .pixelate)

        // 3. RedactionConfig(settings:) 正确透传 AppSettings.unifyRedactionStyle。
        let unifiedSettings = AppSettings(defaultRedactionStyle: .gaussianBlur, unifyRedactionStyle: true)
        let fromUnified = RedactionConfig(settings: unifiedSettings)
        #expect(fromUnified.unifyRedactionStyle == true)
        #expect(fromUnified.resolvedStyle(for: .credential) == .gaussianBlur)

        let categorizedSettings = AppSettings(defaultRedactionStyle: .pixelate, unifyRedactionStyle: false)
        let fromCategorized = RedactionConfig(settings: categorizedSettings)
        #expect(fromCategorized.unifyRedactionStyle == false)
        #expect(fromCategorized.resolvedStyle(for: .credential) == .solidBlock)

        // 4. RedactionMerger.mergeSemanticResults 遵循 resolvedStyle。
        let line = OCRLine(index: 0, text: "SECRET=token-value", bounds: PixelRect(x: 0, y: 0, width: 200, height: 20))
        let finding = SemanticFinding(lineIndex: 0, exactText: "token-value", category: .credential, reason: "密钥")
        let located = RedactionLocator.locate(findings: [finding], in: [line]).located
        let clip = PixelRect(x: 0, y: 0, width: 200, height: 40)

        let unifiedSuggestions = RedactionMerger.mergeSemanticResults(
            located,
            engineID: .foundationModels,
            config: fromUnified,
            clipRect: clip
        )
        #expect(unifiedSuggestions.first?.style == .gaussianBlur)

        let categorizedSuggestions = RedactionMerger.mergeSemanticResults(
            located,
            engineID: .foundationModels,
            config: fromCategorized,
            clipRect: clip
        )
        #expect(categorizedSuggestions.first?.style == .solidBlock)
    }

    @Test("SemanticLineFilter 在常规模式与自定义指令模式下准确过滤噪音行")
    func semanticLineFilterBehavior() {
        let lines = [
            NumberedLine(index: 0, text: "   "),
            NumberedLine(index: 1, text: "⟦R1⟧"),
            NumberedLine(index: 2, text: "⟦R1⟧  ⟦R2⟧"),
            NumberedLine(index: 3, text: "--- === ***"),
            NumberedLine(index: 4, text: "X"),
            NumberedLine(index: 5, text: "9"),
            NumberedLine(index: 6, text: "联系人：张三"),
            NumberedLine(index: 7, text: "API_KEY=⟦R1⟧"),
            NumberedLine(index: 8, text: "⟦R1⟧ ---"),
        ]

        // 常规模式（无自定义指令）：过滤纯空白、纯占位符、纯符号标点及单字符 ASCII 噪音。
        let standardFiltered = SemanticLineFilter.filter(lines, hasCustomDirective: false)
        #expect(standardFiltered.map(\.index) == [6, 7])

        // 自定义指令模式：仅过滤纯空白与纯占位符行，保留符号和单字符行防止漏掉特殊指令。
        let customFiltered = SemanticLineFilter.filter(lines, hasCustomDirective: true)
        #expect(customFiltered.map(\.index) == [3, 4, 5, 6, 7, 8])
    }

    @Test("DegradeReason.shortMessage 覆盖全部场景且精炼非空")
    func degradeReasonShortMessages() {
        let samples: [DegradeReason] = [
            .deviceNotEligible,
            .appleIntelligenceNotEnabled,
            .modelNotReady,
            .aiUnavailable(message: "内嵌本地模型尚未下载，请在设置 → AI 与预设中一键下载"),
            .aiUnavailable(message: "尚未配置 OpenAI 兼容端点地址，请在设置 → AI 与预设中填写"),
            .aiUnavailable(message: "服务维护中"),
            .aiUnavailable(message: String(repeating: "超长错误说明", count: 10)),
            .unsupportedLanguage,
            .guardrailSkippedLines(indices: [1, 3]),
            .rateLimitedOrBusy,
            .timeout,
            .ocrFailed(message: "vision error"),
            .customRegexInvalid(pattern: "[bad"),
            .semanticError(message: "parse failed"),
        ]

        for reason in samples {
            let short = reason.shortMessage
            #expect(!short.isEmpty)
            #expect(short.count <= 20, "shortMessage too long (\(short.count)): \(short)")
            #expect(!reason.localizedMessage.isEmpty)
        }

        #expect(DegradeReason.deviceNotEligible.shortMessage == "未启用 AI 模型（已使用快速打码）")
        #expect(DegradeReason.appleIntelligenceNotEnabled.shortMessage == "未开启 Apple 智能（已快速打码）")
        #expect(DegradeReason.modelNotReady.shortMessage == "AI 模型准备中")
        #expect(DegradeReason.timeout.shortMessage == "AI 分析超时，已保留当前结果")
    }
}
