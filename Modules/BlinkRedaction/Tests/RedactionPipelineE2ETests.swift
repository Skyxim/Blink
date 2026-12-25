import CoreGraphics
import CoreText
import Foundation
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("真实 Vision OCR 端到端与主管线编排测试", .timeLimit(.minutes(1)))
struct RedactionPipelineE2ETests {
    /// 使用 CoreGraphics + CoreText 渲染清晰白底黑字测试图像，并在指定区域绘制多行文本。
    private static func renderTextImage(
        size: CGSize,
        lines: [(text: String, origin: CGPoint)],
        fontSize: CGFloat = 28
    ) -> CGImage {
        let width = Int(size.width)
        let height = Int(size.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        // 填充纯白背景，确保高对比度。
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))

        // CoreGraphics 默认原点在左下角；输入 origin 按左上角像素坐标给定，在此统一翻转绘制。
        let font = CTFontCreateWithName("Menlo" as CFString, fontSize, nil)
        let blackColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

        for item in lines {
            let attributes: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: blackColor,
            ]
            let attrString = CFAttributedStringCreate(nil, item.text as CFString, attributes as CFDictionary)!
            let ctLine = CTLineCreateWithAttributedString(attrString)
            let cgY = size.height - item.origin.y - fontSize
            context.textPosition = CGPoint(x: item.origin.x, y: cgY)
            CTLineDraw(ctLine, context)
        }

        return context.makeImage()!
    }

    @Test("真实 Vision OCR 端到端闭环：提取敏感文本生成整图 PixelRect 且不误打码普通文本")
    func realVisionOCREndToEndWithCropOffset() async throws {
        // 使用紧凑清晰的英文/数字画布与纯 en-US 语言配置，避免冷启动时加载额外 CJK 模型拖慢测试。
        let imageSize = CGSize(width: 960, height: 360)
        // 选区带非零偏移 (80, 40)，验证所有 OCR 与建议坐标已加上 cropRect.origin 偏移回整图坐标系。
        let cropRect = PixelRect(x: 80, y: 40, width: 800, height: 280)

        let image = Self.renderTextImage(
            size: imageSize,
            lines: [
                ("Phone: 13812345678", CGPoint(x: 110, y: 60)),
                ("Email: alice.chen@example.com", CGPoint(x: 110, y: 120)),
                ("Key: sk-proj-AbCdEf1234567890XyZwVu9876", CGPoint(x: 110, y: 180)),
                ("Hello World Project Status Normal", CGPoint(x: 110, y: 250)),
            ],
            fontSize: 24
        )

        var config = RedactionConfig.default
        config.enableSemanticAI = false
        config.detectFaces = false
        config.detectBarcodes = false
        config.ocrLanguages = ["en-US"]

        let pipeline = DefaultRedactionPipeline(semanticEngine: nil)
        let request = RedactionRequest(
            image: image,
            cropRect: cropRect,
            config: config
        )

        var ocrResult: OCRResult?
        var fastSuggestions: [RedactionSuggestion] = []
        var degradedReasons: [DegradeReason] = []
        var summary: RedactionSummary?

        for try await event in pipeline.run(request) {
            switch event {
            case let .ocrCompleted(result):
                ocrResult = result
            case let .suggestions(items, stage):
                if stage == .fast {
                    fastSuggestions.append(contentsOf: items)
                }
            case let .degraded(reason):
                degradedReasons.append(reason)
            case let .finished(done):
                summary = done
            case .skippedLines:
                break
            }
        }

        let unwrappedOCR = try #require(ocrResult, "degraded reasons: \(degradedReasons)")
        #expect(unwrappedOCR.imageSize == imageSize)
        #expect(unwrappedOCR.lines.count >= 4)
        #expect(unwrappedOCR.plainText.contains("13812345678"))
        #expect(unwrappedOCR.plainText.contains("Hello World"))

        // 所有 OCR 行的 bounds 必须已偏移回整图坐标系并落在 cropRect 内。
        for line in unwrappedOCR.lines {
            #expect(line.bounds.rect.minX >= cropRect.rect.minX)
            #expect(line.bounds.rect.minY >= cropRect.rect.minY)
            #expect(line.bounds.rect.maxX <= cropRect.rect.maxX)
            #expect(line.bounds.rect.maxY <= cropRect.rect.maxY)
        }

        // 验证手机、邮箱、API Key 三类敏感项均被真实 OCR + 规则引擎准确命中。
        let hitCategories = Set(fastSuggestions.map(\.category))
        #expect(hitCategories.contains(.phone))
        #expect(hitCategories.contains(.email))
        #expect(hitCategories.contains(.credential))

        // 验证每条建议区域均有效且落在选区整图坐标范围内。
        for suggestion in fastSuggestions {
            #expect(!suggestion.regions.isEmpty)
            for rect in suggestion.regions {
                #expect(!rect.isEmpty)
                #expect(rect.rect.minX >= cropRect.rect.minX)
                #expect(rect.rect.minY >= cropRect.rect.minY)
                #expect(rect.rect.maxX <= cropRect.rect.maxX)
                #expect(rect.rect.maxY <= cropRect.rect.maxY)
            }
        }

        // 验证普通无关文本行未被任何建议误覆盖。
        let normalLine = try #require(
            unwrappedOCR.lines.first { $0.text.localizedCaseInsensitiveContains("Hello World") }
        )
        for suggestion in fastSuggestions {
            for rect in suggestion.regions {
                #expect(!rect.rect.intersects(normalLine.bounds.rect))
            }
        }

        let finalSummary = try #require(summary)
        #expect(finalSummary.totalCount == fastSuggestions.count)
        #expect(finalSummary.unlocatedCount == 0)
    }

    @Test("真实 Vision OCR 纯文本复制接口（独立小图快速闭环）")
    func realVisionOCRPlainTextCopy() async throws {
        let imageSize = CGSize(width: 480, height: 100)
        let cropRect = PixelRect(x: 0, y: 0, width: 480, height: 100)
        let image = Self.renderTextImage(
            size: imageSize,
            lines: [("Blink Copy Test 2026", CGPoint(x: 24, y: 32))],
            fontSize: 26
        )

        let pipeline = DefaultRedactionPipeline(semanticEngine: nil)
        let plainText = try await pipeline.recognizePlainText(
            in: image,
            cropRect: cropRect,
            languages: ["en-US"]
        )
        #expect(plainText.contains("Blink"))
        #expect(plainText.contains("2026"))
    }

    @Test("主管线支持 OCR 缓存复用、修改 Prompt 仅重跑语义通道及护栏跳过行上报")
    func pipelineOCRCacheAndSemanticStreamingOrchestration() async throws {
        let ocrStub = CountingOCRServiceStub(lines: [
            OCRLine(index: 0, text: "机密客户：星河科技有限公司", bounds: PixelRect(x: 20, y: 20, width: 300, height: 24)),
            OCRLine(index: 1, text: "内部密钥：sk-proj-AbCdEf1234567890XyZ", bounds: PixelRect(x: 20, y: 60, width: 380, height: 24)),
            OCRLine(index: 2, text: "高风险讨论片段", bounds: PixelRect(x: 20, y: 100, width: 200, height: 24)),
        ])
        let semanticStub = StubReportingSemanticEngine()
        let pipeline = DefaultRedactionPipeline(
            ocrService: ocrStub,
            visualDetector: EmptyVisualDetectorStub(),
            semanticEngine: semanticStub
        )

        let image = Self.renderTextImage(size: CGSize(width: 450, height: 200), lines: [])
        let docID = UUID()
        let cropRect = PixelRect(x: 0, y: 0, width: 450, height: 200)

        // 第一次完整运行（快速 + 语义）。
        var stageOrder: [RedactionStage] = []
        var skippedLinesEvents: [[Int]] = []
        var firstSummary: RedactionSummary?

        for try await event in pipeline.run(
            RedactionRequest(
                documentID: docID,
                image: image,
                cropRect: cropRect,
                config: .default,
                preset: BuiltInPromptPresets.general,
                customDirective: "隐藏客户公司名",
                skipFastChannel: false
            )
        ) {
            switch event {
            case let .suggestions(_, stage):
                stageOrder.append(stage)
            case let .skippedLines(indices, _):
                skippedLinesEvents.append(indices)
            case let .finished(summary):
                firstSummary = summary
            case .ocrCompleted, .degraded:
                break
            }
        }

        #expect(await ocrStub.callCount == 1)
        #expect(stageOrder == [.fast, .semantic])
        #expect(skippedLinesEvents == [[2]])
        #expect(firstSummary?.unlocatedCount == 1)
        #expect(firstSummary?.skippedLineIndices == [2])

        // 验证送入语义模型的行文本已将第 1 行高敏密钥替换为 ⟦R1⟧。
        let capturedInput = await semanticStub.lastInput
        #expect(capturedInput?.lines[1].text == "内部密钥：⟦R1⟧")

        // 第二次仅修改 Prompt 并设置 skipFastChannel = true，验证直接复用 OCR 缓存且不再重复调用 OCR。
        var rerunStages: [RedactionStage] = []
        for try await event in pipeline.run(
            RedactionRequest(
                documentID: docID,
                image: image,
                cropRect: cropRect,
                config: .default,
                preset: BuiltInPromptPresets.developer,
                customDirective: "仅保留公司名",
                skipFastChannel: true
            )
        ) {
            if case let .suggestions(_, stage) = event {
                rerunStages.append(stage)
            }
        }

        #expect(await ocrStub.callCount == 1)
        #expect(rerunStages == [.semantic])
    }

    @Test("缓存按配置失效且视觉检测失败显式降级")
    func pipelineCacheConfigFingerprintAndVisualFailureDegrade() async throws {
        let ocrStub = CountingOCRServiceStub(lines: [
            OCRLine(index: 0, text: "联系人张三", bounds: PixelRect(x: 20, y: 20, width: 180, height: 24)),
        ])
        let failingVisual = FailingVisualDetector()
        let pipeline = DefaultRedactionPipeline(
            ocrService: ocrStub,
            visualDetector: failingVisual,
            semanticEngine: nil
        )
        let image = Self.renderTextImage(size: CGSize(width: 300, height: 120), lines: [])
        let crop = PixelRect(x: 0, y: 0, width: 300, height: 120)
        let docID = UUID()

        var degrades: [DegradeReason] = []
        for try await event in pipeline.run(
            RedactionRequest(
                documentID: docID,
                image: image,
                cropRect: crop,
                config: .default,
                skipFastChannel: false
            )
        ) {
            if case let .degraded(reason) = event { degrades.append(reason) }
        }
        #expect(await ocrStub.callCount == 1)
        #expect(degrades.contains { $0.localizedMessage.contains("视觉敏感项检测失败") })

        var secondConfig = RedactionConfig.default
        secondConfig.detectFaces = false
        for try await _ in pipeline.run(
            RedactionRequest(
                documentID: docID,
                image: image,
                cropRect: crop,
                config: secondConfig,
                skipFastChannel: true
            )
        ) {}
        #expect(await ocrStub.callCount == 2)
    }

    @Test("前置噪音过滤后若无剩余文本行，主管线直接跳过语义推理不调用模型")
    func pipelineSkipsSemanticInferenceWhenAllLinesFilteredOut() async throws {
        // 第 0 行是纯密钥（占位替换为 ⟦R1⟧），其余为空白、纯标点与单字符 ASCII 噪音。
        let ocrStub = CountingOCRServiceStub(lines: [
            OCRLine(index: 0, text: "sk-proj-AbCdEf1234567890XyZ", bounds: PixelRect(x: 20, y: 20, width: 320, height: 24)),
            OCRLine(index: 1, text: "   ", bounds: PixelRect(x: 20, y: 50, width: 80, height: 24)),
            OCRLine(index: 2, text: "------", bounds: PixelRect(x: 20, y: 80, width: 120, height: 24)),
            OCRLine(index: 3, text: "x", bounds: PixelRect(x: 20, y: 110, width: 20, height: 24)),
        ])
        let semanticStub = StubReportingSemanticEngine()
        let pipeline = DefaultRedactionPipeline(
            ocrService: ocrStub,
            visualDetector: EmptyVisualDetectorStub(),
            semanticEngine: semanticStub
        )

        let image = Self.renderTextImage(size: CGSize(width: 450, height: 200), lines: [])
        let request = RedactionRequest(
            image: image,
            cropRect: PixelRect(x: 0, y: 0, width: 450, height: 200),
            config: .default,
            preset: BuiltInPromptPresets.general,
            customDirective: nil,
            skipFastChannel: false
        )

        var stages: [RedactionStage] = []
        for try await event in pipeline.run(request) {
            if case let .suggestions(_, stage) = event {
                stages.append(stage)
            }
        }

        // 快速通道正常命中密钥，但语义模型零调用。
        #expect(stages == [.fast])
        #expect(await semanticStub.analyzeCallCount == 0)
    }
}

// MARK: - 编排测试桩

private actor CountingOCRServiceStub: OCRService {
    let lines: [OCRLine]
    private(set) var callCount = 0

    init(lines: [OCRLine]) {
        self.lines = lines
    }

    func recognize(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String],
        usesLanguageCorrection: Bool
    ) async throws -> OCRResult {
        callCount += 1
        return OCRResult(
            imageSize: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)),
            lines: lines
        )
    }
}

private struct EmptyVisualDetectorStub: VisualDetector {
    func detect(in image: CGImage, cropRect: PixelRect, config: RedactionConfig) async throws -> [VisualDetection] {
        []
    }
}

private struct FailingVisualDetector: VisualDetector {
    func detect(in image: CGImage, cropRect: PixelRect, config: RedactionConfig) async throws -> [VisualDetection] {
        throw URLError(.cannotDecodeContentData)
    }
}

private actor StubReportingSemanticEngine: ReportingSemanticRedactionEngine {
    nonisolated let id: EngineID = .foundationModels
    private(set) var lastInput: SemanticInput?
    private(set) var analyzeCallCount = 0

    func detailedAvailability() async -> DetailedEngineAvailability {
        .available
    }

    func availability() async -> EngineAvailability {
        .available
    }

    func prewarm() async {}

    nonisolated func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    nonisolated func analyzeWithEvents(_ input: SemanticInput) -> AsyncThrowingStream<SemanticEngineEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.recordInput(input)
                continuation.yield(.findings([
                    SemanticFinding(lineIndex: 0, exactText: "星河科技有限公司", category: .organization, reason: "客户公司名"),
                    SemanticFinding(lineIndex: 0, exactText: "模型幻觉片段", category: .custom, reason: "无法定位测试"),
                ]))
                continuation.yield(.skippedLines(indices: [2], reason: "系统安全策略跳过该行"))
                continuation.finish()
            }
        }
    }

    private func recordInput(_ input: SemanticInput) {
        analyzeCallCount += 1
        lastInput = input
    }
}
