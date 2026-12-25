import CoreGraphics
import Foundation
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("多后端 AI 打码、NLTagger NER 与统一路由器测试", .timeLimit(.minutes(1)))
struct MultiBackendRedactionTests {
    // MARK: - NaturalLanguage NER

    @Test("NaturalLanguageNERDetector 识别人名/组织/地名，支持开关并过滤停用词与单字误报")
    func naturalLanguageNERDetectionAndFiltering() {
        let detector = NaturalLanguageNERDetector()
        let lines = [
            OCRLine(
                index: 0,
                text: "Tim Cook met Alice Johnson at Microsoft Corporation in San Francisco.",
                bounds: PixelRect(x: 10, y: 10, width: 600, height: 24)
            ),
            OCRLine(
                index: 1,
                text: "联系人张三来自北京清华大学",
                bounds: PixelRect(x: 10, y: 40, width: 320, height: 24)
            ),
            OCRLine(
                index: 2,
                text: "Hello World Project Status Normal Settings Cancel Save",
                bounds: PixelRect(x: 10, y: 70, width: 520, height: 24)
            ),
            OCRLine(
                index: 3,
                text: "DefaultRedactionPipeline 设置 取消 确定 保存",
                bounds: PixelRect(x: 10, y: 100, width: 420, height: 24)
            ),
        ]

        var enabledConfig = RedactionConfig.default
        enabledConfig.enableNaturalLanguageNER = true
        let matches = detector.detect(in: lines, config: enabledConfig)

        #expect(!matches.isEmpty)
        for match in matches {
            #expect(match.source == .rule(ruleID: "nl.ner"))
            #expect(match.ruleID == "nl.ner")
            #expect(match.matchedText.count >= 2)
            #expect([.personName, .organization, .address].contains(match.category))
        }

        // 第 0 行英文内置 NER（所有 macOS 系统镜像均预置）必须准确识别人名、组织与地名，
        // 且第 2、3 行中英文 UI/代码停用词不被误报。
        let line0Matches = matches.filter { $0.spans.first?.lineIndex == 0 }
        let line1Matches = matches.filter { $0.spans.first?.lineIndex == 1 }
        #expect(line0Matches.contains { $0.category == .personName })
        #expect(line0Matches.contains { $0.category == .organization || $0.category == .address })

        // 简体中文 NLTagger .nameType 依赖系统按需下载语言资产（无头 en_US CI 镜像可能未预装）；
        // 当宿主系统具备中文 NER 能力时，严格校验人名命中准确性。
        if !line1Matches.isEmpty {
            #expect(line1Matches.contains { $0.category == .personName && $0.matchedText.contains("张三") })
        }
        let stopwordLineMatches = matches.filter { ($0.spans.first?.lineIndex ?? -1) >= 2 }
        #expect(stopwordLineMatches.isEmpty)

        // 关闭开关时必须返回空集合。
        var disabledConfig = RedactionConfig.default
        disabledConfig.enableNaturalLanguageNER = false
        #expect(detector.detect(in: lines, config: disabledConfig).isEmpty)
    }

    // MARK: - SemanticResponseParser

    @Test("SemanticResponseParser 容错解析纯 JSON、Markdown 代码块、思考标签与裸数组")
    func semanticResponseParserFormats() throws {
        // 1. 纯 JSON 对象
        let plainJSON = """
        {"findings":[{"lineIndex":1,"exactText":"张三","category":"personName","reason":"真实姓名"}]}
        """
        let parsedPlain = try SemanticResponseParser.parse(plainJSON)
        #expect(parsedPlain.count == 1)
        #expect(parsedPlain[0] == SemanticFinding(lineIndex: 1, exactText: "张三", category: .personName, reason: "真实姓名"))

        // 2. Qwen3 <think> + Markdown ```json 代码块 + snake_case 字段
        let thinkingMarkdown = """
        <think>
        我先检查一下哪一行包含敏感信息……第 2 行有公司名。
        </think>
        以下是识别结果：
        ```json
        {
          "findings": [
            {"line_index": "2", "exact_text": "星河科技有限公司", "category": "company", "reason": "客户企业"}
          ]
        }
        ```
        """
        let parsedMarkdown = try SemanticResponseParser.parse(thinkingMarkdown)
        #expect(parsedMarkdown.count == 1)
        #expect(parsedMarkdown[0].lineIndex == 2)
        #expect(parsedMarkdown[0].exactText == "星河科技有限公司")
        #expect(parsedMarkdown[0].category == .organization)

        // 3. 裸 JSON 数组 + 未知类别回退 .custom + 空文本过滤
        let bareArray = """
        [
          {"lineIndex": 0, "exactText": "内部项目代号X", "category": "unknown_kind"},
          {"lineIndex": 0, "exactText": "   ", "category": "custom"}
        ]
        """
        let parsedBare = try SemanticResponseParser.parse(bareArray)
        #expect(parsedBare.count == 1)
        #expect(parsedBare[0].category == .custom)
        #expect(parsedBare[0].reason == "AI 语义识别")

        // 4. 非 JSON 文本应抛出解析错误
        #expect(throws: SemanticResponseParseError.self) {
            _ = try SemanticResponseParser.parse("抱歉，我无法处理该请求。")
        }
    }

    // MARK: - OpenAICompatibleEngine

    @Test("OpenAICompatibleEngine 携带 Keychain 密钥请求、自动回退 response_format 并测试连通性")
    func openAICompatibleEngineCompletionFallbackAndTestConnection() async throws {
        let hostToken = "mock-\(UUID().uuidString.lowercased()).local"
        let baseURLString = "http://\(hostToken)/v1"

        let requestCounter = LockedCounter()
        let capturedAuthHeaders = LockedStringList()

        MockURLProtocol.register(host: hostToken) { request in
            let path = request.url?.path ?? ""
            if let auth = request.value(forHTTPHeaderField: "Authorization") {
                capturedAuthHeaders.append(auth)
            }

            if path.hasSuffix("/models") {
                let body = Data(#"{"data":[{"id":"qwen3:4b"},{"id":"qwen3:1.7b"}]}"#.utf8)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            if path.hasSuffix("/chat/completions") {
                let attempt = requestCounter.increment()
                let bodyData = Self.readBody(from: request)
                let bodyText = String(data: bodyData, encoding: .utf8) ?? ""
                if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                    #expect((json["temperature"] as? Double) == 0)
                    #expect((json["max_tokens"] as? Int) == 512)
                }

                // 第一次带 response_format 模拟不支持该参数的后端返回 HTTP 400。
                if attempt == 1, bodyText.contains("response_format") {
                    let errBody = Data(#"{"error":{"message":"response_format not supported"}}"#.utf8)
                    let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                    return (response, errBody)
                }

                // 第二次重试不带 response_format，返回 Markdown 包裹 JSON。
                let content = """
                ```json
                {"findings":[{"lineIndex":0,"exactText":"林晓明","category":"personName","reason":"联系人姓名"}]}
                ```
                """
                let payload: [String: Any] = [
                    "choices": [
                        ["message": ["content": content]],
                    ],
                ]
                let completionData = try JSONSerialization.data(withJSONObject: payload)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, completionData)
            }

            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        defer { MockURLProtocol.unregister(host: hostToken) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        sessionConfig.urlCache = nil
        let session = URLSession(configuration: sessionConfig)

        let secretStore = InMemorySecretStore()
        try secretStore.saveAPIKey("sk-mock-secret", account: KeychainSecretStore.openAIAPIKeyAccount)

        let config = OpenAICompatibleConfig(
            provider: .custom,
            baseURL: baseURLString,
            modelName: "qwen3:1.7b",
            timeoutSeconds: 15
        )
        let engine = OpenAICompatibleEngine(
            configProvider: { config },
            secretStore: secretStore,
            session: session
        )

        #expect(await engine.detailedAvailability() == .available)

        // 1. 校验 testConnection 返回排序后的模型列表。
        let models = try await engine.testConnection(config: config, apiKey: "sk-mock-secret")
        #expect(models == ["qwen3:1.7b", "qwen3:4b"])

        // 2. 校验 chat/completions 自动从 response_format 400 回退并解析 findings。
        let prompt = SemanticPromptBuilder.build(preset: BuiltInPromptPresets.general, customDirective: nil)
        let input = SemanticInput(
            lines: [NumberedLine(index: 0, text: "联系人：林晓明")],
            prompt: prompt
        )
        var findings: [SemanticFinding] = []
        var degrades: [DegradeReason] = []
        for try await event in engine.analyzeWithEvents(input) {
            switch event {
            case let .findings(batch):
                findings.append(contentsOf: batch)
            case let .degraded(reason):
                degrades.append(reason)
            case .skippedLines:
                break
            }
        }

        #expect(degrades.isEmpty)
        #expect(requestCounter.value == 2)
        #expect(findings.count == 1)
        #expect(findings[0].exactText == "林晓明")
        #expect(findings[0].category == .personName)
        #expect(capturedAuthHeaders.values.allSatisfy { $0 == "Bearer sk-mock-secret" })
    }

    @Test("OpenAICompatibleEngine 未配置模型或地址时报告不可用")
    func openAICompatibleUnavailableWhenUnconfigured() async {
        let engine = OpenAICompatibleEngine(configProvider: { OpenAICompatibleConfig() })
        let availability = await engine.detailedAvailability()
        if case .unavailable = availability {
            #expect(true)
        } else {
            Issue.record("expected unavailable when modelName is empty")
        }
    }

    @Test("OpenAICompatibleEngine 截断/空决策响应产生显式降级而非空命中")
    func openAICompatibleTruncatedDecisionDegrades() async throws {
        let hostToken = "mock-truncated-\(UUID().uuidString.lowercased()).local"
        let baseURLString = "http://\(hostToken)/v1"
        MockURLProtocol.register(host: hostToken) { request in
            let content = #"{"person_name":[1]}"#
            let payload: [String: Any] = [
                "choices": [
                    [
                        "message": ["content": content],
                        "finish_reason": "length",
                    ],
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, data)
        }
        defer { MockURLProtocol.unregister(host: hostToken) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: sessionConfig)
        let config = OpenAICompatibleConfig(
            provider: .custom,
            baseURL: baseURLString,
            modelName: "mock-model",
            timeoutSeconds: 15
        )
        let engine = OpenAICompatibleEngine(
            configProvider: { config },
            secretStore: InMemorySecretStore(),
            session: session,
            chunkTokenBudget: 256
        )
        let input = SemanticDecisionInput(
            sceneGraph: ScreenSceneGraph(
                imageSize: .zero,
                cropRect: PixelRect(x: 0, y: 0, width: 10, height: 10),
                regions: [],
                maskedLines: [],
                candidateSpansByLine: [:],
                candidatesByID: [:],
                tableColumnsByID: [:]
            ),
            prompt: SemanticPromptBuilder.build(preset: BuiltInPromptPresets.general, customDirective: nil),
            openAIConfig: config
        )

        // 通过纯解析入口验证 finish_reason=length 不会被当作合法决策。
        let payload = #"{"choices":[{"message":{"content":"{\"person_name\":[1]}"},"finish_reason":"length"}]}"#
        #expect(throws: OpenAICompatibleError.self) {
            _ = try OpenAICompatibleEngine.extractCompletionContent(from: Data(payload.utf8))
        }
    }

    @Test("OpenAICompatibleEngine 多分块启用最多 2 路受控并发并流式输出 findings")
    func openAICompatibleEngineBoundedConcurrencyForMultipleChunks() async throws {
        let hostToken = "mock-concurrent-\(UUID().uuidString.lowercased()).local"
        let baseURLString = "http://\(hostToken)/v1"

        let concurrencyTracker = ConcurrencyTracker()
        let requestCounter = LockedCounter()

        MockURLProtocol.register(host: hostToken) { request in
            let current = concurrencyTracker.enter()
            defer { concurrencyTracker.exit() }
            _ = current
            let seq = requestCounter.increment()
            // 轻微延迟使并行请求真实重叠以验证并发上限 ≤ 2。
            Thread.sleep(forTimeInterval: 0.04)

            let content = #"{"findings":[{"lineIndex":0,"exactText":"条目\#(seq)","category":"custom","reason":"测试"}]}"#
            let payload: [String: Any] = [
                "choices": [
                    ["message": ["content": content]],
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, data)
        }
        defer { MockURLProtocol.unregister(host: hostToken) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)

        let config = OpenAICompatibleConfig(
            provider: .ollama,
            baseURL: baseURLString,
            modelName: "qwen3:1.7b",
            timeoutSeconds: 15
        )
        let engine = OpenAICompatibleEngine(
            configProvider: { config },
            secretStore: InMemorySecretStore(),
            session: session,
            chunkTokenBudget: 256,
            maxOutputTokens: 512,
            maxConcurrentChunks: 2
        )

        let lines = (0 ..< 16).map { idx in
            NumberedLine(index: idx, text: "第\(idx)行测试记录：客户公司名称星河科技有限公司敏感项目详细描述信息 0123456789")
        }
        let prompt = SemanticPromptBuilder.build(preset: BuiltInPromptPresets.general, customDirective: nil)
        let input = SemanticInput(lines: lines, prompt: prompt)

        var findings: [SemanticFinding] = []
        var degrades: [DegradeReason] = []
        for try await event in engine.analyzeWithEvents(input) {
            switch event {
            case let .findings(batch):
                findings.append(contentsOf: batch)
            case let .degraded(reason):
                degrades.append(reason)
            case .skippedLines:
                break
            }
        }

        #expect(degrades.isEmpty)
        #expect(requestCounter.value >= 3)
        #expect(findings.count == requestCounter.value)
        #expect(concurrencyTracker.maxObserved <= 2)
    }

    @Test("OpenAICompatible 投影决策严格区分无命中、缺项与畸形 JSON")
    func openAICompatibleProjectionDecisionStates() async throws {
        let hostToken = "mock-projection-\(UUID().uuidString.lowercased()).local"
        let baseURLString = "http://\(hostToken)/v1"
        let requests = LockedCounter()
        let responseContent = LockedString(#"{"person_name":[]}"#)
        MockURLProtocol.register(host: hostToken) { request in
            _ = requests.increment()
            let payload: [String: Any] = [
                "choices": [[
                    "message": ["content": responseContent.get()],
                    "finish_reason": "stop",
                ]],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, data)
        }
        defer { MockURLProtocol.unregister(host: hostToken) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: sessionConfig)
        let config = OpenAICompatibleConfig(
            provider: .custom,
            baseURL: baseURLString,
            modelName: "mock-model",
            timeoutSeconds: 15
        )
        let engine = OpenAICompatibleEngine(
            configProvider: { config },
            secretStore: InMemorySecretStore(),
            session: session,
            chunkTokenBudget: 256
        )
        let lines = [
            OCRLine(index: 0, text: "联系人：张三", bounds: PixelRect(x: 20, y: 20, width: 220, height: 24)),
        ]
        let crop = PixelRect(x: 0, y: 0, width: 400, height: 120)
        let graph = ScreenTextGraphBuilder.build(ocrLines: lines, imageSize: CGSize(width: 400, height: 120), cropRect: crop)
        let rule = RuleProjection.analyze(graph: graph, ocrLines: lines, config: .default)
        let projection = AIProjection.build(graph: graph, ruleResult: rule, ocrLines: lines, visualDetections: [])
        let input = SemanticDecisionInput(
            sceneGraph: ScreenSceneGraph(
                imageSize: .zero,
                cropRect: crop,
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
            openAIConfig: config
        )

        var degraded = false
        for try await event in engine.decide(input) {
            if case .degraded = event { degraded = true }
        }
        #expect(requests.value == 1)
        // 兼容端点也不能把缺少本次发送槽位的响应当作无命中。
        #expect(degraded)

        let firstDegradeCount = requests.value
        let completeContent = #"{"person_name":[1]}"#
        responseContent.set(completeContent)
        degraded = false
        for try await event in engine.decide(input) {
            if case .degraded = event { degraded = true }
        }
        #expect(!degraded)
        #expect(requests.value > firstDegradeCount)

        responseContent.set("这不是 JSON 决策")
        degraded = false
        for try await event in engine.decide(input) {
            if case .degraded = event { degraded = true }
        }
        #expect(degraded)
    }

    // MARK: - SemanticEngineRouter & DegradeReason

    @Test("SemanticEngineRouter 在 auto 与显式模式下严格按优先级路由，并向管线传递真实 EngineID")
    func semanticEngineRouterPriorityAndPipelineIntegration() async throws {
        let appleReady = StubSemanticBackend(id: .foundationModels, status: .available)
        let appleBlocked = StubSemanticBackend(id: .foundationModels, status: .unavailable(.deviceNotEligible))
        let mlxReady = StubSemanticBackend(id: .mlxText, status: .available)
        let mlxMissing = StubSemanticBackend(
            id: .mlxText,
            status: .unavailable(.aiUnavailable(message: "内嵌本地模型尚未下载"))
        )
        let openAIReady = StubSemanticBackend(id: .openAICompatible, status: .available)

        let configuredOpenAI = OpenAICompatibleConfig(
            provider: .ollama,
            baseURL: "http://127.0.0.1:11434/v1",
            modelName: "qwen3:1.7b"
        )

        // 1. auto: Apple 可用时首选 Apple。
        let router1 = SemanticEngineRouter(
            foundationModelsEngine: appleReady,
            embeddedMLXEngine: mlxReady,
            openAICompatibleEngine: openAIReady,
            settingsProvider: { AppSettings(aiEnginePreference: .auto, openAICompatible: configuredOpenAI) }
        )
        if case let .resolved(chosen) = await router1.resolveEngine() {
            #expect(chosen.id == .foundationModels)
        } else {
            Issue.record("expected Apple Intelligence to be selected first in auto mode")
        }

        // 2. auto: Apple 不可用 → 回退到内嵌 MLX。
        let router2 = SemanticEngineRouter(
            foundationModelsEngine: appleBlocked,
            embeddedMLXEngine: mlxReady,
            openAICompatibleEngine: openAIReady,
            settingsProvider: { AppSettings(aiEnginePreference: .auto, openAICompatible: configuredOpenAI) }
        )
        if case let .resolved(chosen) = await router2.resolveEngine() {
            #expect(chosen.id == .mlxText)
        } else {
            Issue.record("expected embedded MLX to be selected second in auto mode")
        }

        // 3. auto: Apple & MLX 均不可用 → 回退到已配置的 OpenAI 兼容端点。
        let router3 = SemanticEngineRouter(
            foundationModelsEngine: appleBlocked,
            embeddedMLXEngine: mlxMissing,
            openAICompatibleEngine: openAIReady,
            settingsProvider: { AppSettings(aiEnginePreference: .auto, openAICompatible: configuredOpenAI) }
        )
        if case let .resolved(chosen) = await router3.resolveEngine() {
            #expect(chosen.id == .openAICompatible)
        } else {
            Issue.record("expected OpenAI-compatible engine to be selected third in auto mode")
        }

        // 4. auto: 全部不可用 → 透出友好的 deviceNotEligible 降级提示。
        let router4 = SemanticEngineRouter(
            foundationModelsEngine: appleBlocked,
            embeddedMLXEngine: mlxMissing,
            openAICompatibleEngine: openAIReady,
            settingsProvider: { AppSettings(aiEnginePreference: .auto, openAICompatible: OpenAICompatibleConfig()) }
        )
        if case let .unavailable(reason) = await router4.resolveEngine() {
            #expect(reason == .deviceNotEligible)
            #expect(reason.localizedMessage.contains("国行"))
            #expect(reason.localizedMessage.contains("OpenAI"))
        } else {
            Issue.record("expected unavailable when no backend is ready")
        }

        // 5. 显式选择 embeddedMLX 且未下载 → 返回明确降级原因而不回退其他引擎。
        let router5 = SemanticEngineRouter(
            foundationModelsEngine: appleReady,
            embeddedMLXEngine: mlxMissing,
            openAICompatibleEngine: openAIReady,
            settingsProvider: { AppSettings(aiEnginePreference: .embeddedMLX, openAICompatible: configuredOpenAI) }
        )
        if case let .unavailable(reason) = await router5.resolveEngine() {
            #expect(reason.localizedMessage.contains("尚未下载"))
        } else {
            Issue.record("expected explicit embeddedMLX preference to report missing model")
        }

        // 6. 与 DefaultRedactionPipeline 联调：通过 RedactionConfig(settings:) 动态切换至 MLX 并保留真实 EngineID。
        let pipeline = DefaultRedactionPipeline(
            ocrService: StaticOCRStub(lines: [
                OCRLine(index: 0, text: "机密代号：白鲸计划", bounds: PixelRect(x: 10, y: 10, width: 220, height: 24)),
            ]),
            visualDetector: EmptyVisualStub(),
            semanticEngine: router1
        )
        let dynamicSettings = AppSettings(
            aiRedactionEnabled: true,
            fastRedaction: FastRedactionPreferences(personName: false, address: false, organization: false),
            aiEnginePreference: .embeddedMLX
        )
        let image = Self.makeBlankImage()
        let request = RedactionRequest(
            image: image,
            cropRect: PixelRect(x: 0, y: 0, width: 240, height: 60),
            config: RedactionConfig(settings: dynamicSettings)
        )

        var semanticSuggestions: [RedactionSuggestion] = []
        for try await event in pipeline.run(request) {
            if case let .suggestions(items, .semantic) = event {
                semanticSuggestions.append(contentsOf: items)
            }
        }
        #expect(semanticSuggestions.count == 1)
        #expect(semanticSuggestions[0].source == .semantic(engineID: EngineID.mlxText.rawValue))
    }

    // MARK: - 测试辅助

    private static func makeBlankImage() -> CGImage {
        let context = CGContext(
            data: nil,
            width: 240,
            height: 60,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return context.makeImage()!
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

// MARK: - 并发安全测试替身

private final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func saveAPIKey(_ apiKey: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[account] = apiKey
    }

    func loadAPIKey(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    func deleteAPIKey(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: account)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func append(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        items.append(value)
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String

    init(_ value: String) {
        self.value = value
    }

    func set(_ newValue: String) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ConcurrencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var peak = 0

    var maxObserved: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }

    func enter() -> Int {
        lock.lock()
        defer { lock.unlock() }
        active += 1
        if active > peak {
            peak = active
        }
        return active
    }

    func exit() {
        lock.lock()
        defer { lock.unlock() }
        active = max(0, active - 1)
    }
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

    static func register(
        host: String,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        lock.lock()
        defer { lock.unlock() }
        handlers[host] = handler
    }

    static func unregister(host: String) {
        lock.lock()
        defer { lock.unlock() }
        handlers.removeValue(forKey: host)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        lock.lock()
        defer { lock.unlock() }
        return handlers[host] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let handler = Self.handlers[host]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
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

private struct StubSemanticBackend: ReportingSemanticRedactionEngine {
    let id: EngineID
    let status: DetailedEngineAvailability

    func detailedAvailability() async -> DetailedEngineAvailability { status }
    func availability() async -> EngineAvailability { status.engineAvailability }
    func prewarm() async {}

    func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error> {
        AsyncThrowingStream { continuation in
            continuation.yield([
                SemanticFinding(lineIndex: 0, exactText: "白鲸计划", category: .custom, reason: "测试命中"),
            ])
            continuation.finish()
        }
    }

    func analyzeWithEvents(_ input: SemanticInput) -> AsyncThrowingStream<SemanticEngineEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.findings([
                SemanticFinding(lineIndex: 0, exactText: "白鲸计划", category: .custom, reason: "测试命中"),
            ]))
            continuation.finish()
        }
    }
}

private struct StaticOCRStub: OCRService {
    let lines: [OCRLine]

    func recognize(
        in image: CGImage,
        cropRect: PixelRect,
        languages: [String],
        usesLanguageCorrection: Bool
    ) async throws -> OCRResult {
        OCRResult(
            imageSize: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)),
            lines: lines
        )
    }
}

private struct EmptyVisualStub: VisualDetector {
    func detect(in image: CGImage, cropRect: PixelRect, config: RedactionConfig) async throws -> [VisualDetection] {
        []
    }
}
