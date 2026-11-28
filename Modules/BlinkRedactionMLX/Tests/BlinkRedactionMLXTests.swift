import CoreGraphics
import Foundation
import BlinkCore
import BlinkRedaction
import Testing
@testable import BlinkRedactionMLX

@Suite("BlinkRedactionMLX 目录、管理器状态与引擎可用性测试", .timeLimit(.minutes(1)))
struct BlinkRedactionMLXTests {
    @Test("EmbeddedModelCatalog 提供 3 款精选 4-bit 中文模型且路径净化稳定")
    func embeddedModelCatalogIntegrity() {
        #expect(EmbeddedModelCatalog.all.count == 3)
        #expect(EmbeddedModelCatalog.all.filter(\.isRecommended).count == 1)
        #expect(EmbeddedModelCatalog.descriptor(for: EmbeddedModelConfig.defaultModelID)?.isRecommended == true)
        #expect(EmbeddedModelCatalog.sanitizedDirectoryName(for: "mlx-community/Qwen3-1.7B-4bit") == "mlx-community__Qwen3-1.7B-4bit")
    }

    @Test("MLXModelManager 与 MLXTextEngine 准确识别未安装/已安装目录并支持删除与状态流")
    func modelManagerDiskDetectionAndEngineAvailability() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("blink-mlx-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let modelID = EmbeddedModelCatalog.qwen3_1_7B.id
        let manager = MLXModelManager(modelsRootURL: tempRoot)
        let engine = MLXTextEngine(
            modelManager: manager,
            configProvider: { EmbeddedModelConfig(selectedModelID: modelID) }
        )

        // 1. 未安装时状态为 .notInstalled，且 MLXTextEngine 返回明确的未下载降级提示。
        #expect(await manager.status(for: modelID) == .notInstalled)
        #expect(await manager.installedDirectory(for: modelID) == nil)

        let unavailable = await engine.detailedAvailability()
        if case let .unavailable(.aiUnavailable(message)) = unavailable {
            #expect(message == MLXTextEngine.notDownloadedMessage)
        } else {
            Issue.record("expected unavailable with notDownloadedMessage when model is missing")
        }

        // 2. 写入模拟的完整模型文件（config.json + model.safetensors），校验自动识别为 .installed。
        let modelDir = manager.modelDirectory(for: modelID)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"qwen3\"}".utf8).write(to: modelDir.appendingPathComponent("config.json"))
        try Data(repeating: 0xAB, count: 1024).write(to: modelDir.appendingPathComponent("model.safetensors"))

        let installedStatus = await manager.status(for: modelID)
        if case let .installed(sizeBytes) = installedStatus {
            #expect(sizeBytes >= 1024)
        } else {
            Issue.record("expected .installed status after placing config.json and safetensors")
        }
        #expect(await manager.installedDirectory(for: modelID) == modelDir)
        #expect(await engine.detailedAvailability() == .available)

        // 3. 删除模型后恢复 .notInstalled。
        try await manager.deleteModel(modelID: modelID)
        #expect(await manager.status(for: modelID) == .notInstalled)
        #expect(await manager.installedDirectory(for: modelID) == nil)
    }

    @Test("MLXModelManager 镜像 URL 规范化校验")
    func mirrorEndpointNormalization() {
        #expect(MLXModelManager.normalizedMirrorEndpoint("https://hf-mirror.com") == "https://hf-mirror.com")
        #expect(MLXModelManager.normalizedMirrorEndpoint("  ") == nil)
        #expect(MLXModelManager.normalizedMirrorEndpoint("ftp://invalid.host") == nil)
        #expect(MLXModelManager.normalizedMirrorEndpoint(nil) == nil)
    }

    @Test("MLXTextEngine 默认收紧 maxOutputTokens 为 512、decisionMaxOutputTokens 为 128 并支持外部注入覆盖")
    func mlxTextEngineTokenBudgets() {
        let manager = MLXModelManager()
        let defaultEngine = MLXTextEngine(modelManager: manager)
        #expect(defaultEngine.maxOutputTokens == 512)
        #expect(defaultEngine.decisionMaxOutputTokens == 128)
        #expect(defaultEngine.chunkTokenBudget == 1200)
        #expect(defaultEngine.requiresSoMImage == false)

        let decisionEngine: any SemanticDecisionEngine = defaultEngine
        #expect(decisionEngine.id == .mlxText)
        #expect(decisionEngine.requiresSoMImage == false)

        let customEngine = MLXTextEngine(
            modelManager: manager,
            chunkTokenBudget: 2048,
            maxOutputTokens: 1024,
            decisionMaxOutputTokens: 256
        )
        #expect(customEngine.maxOutputTokens == 1024)
        #expect(customEngine.decisionMaxOutputTokens == 256)
        #expect(customEngine.chunkTokenBudget == 2048)
    }

    @Test("MLXTextEngine 模型未下载时 decide(_:) 产出带指引文案的 .degraded 事件并支持配置覆盖")
    func decideYieldsDegradedWhenModelNotDownloaded() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("blink-mlx-decision-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let manager = MLXModelManager(modelsRootURL: tempRoot)
        let engine = MLXTextEngine(
            modelManager: manager,
            configProvider: { EmbeddedModelConfig(selectedModelID: EmbeddedModelCatalog.qwen3_1_7B.id) }
        )

        let sceneGraph = makeSampleSceneGraph()
        let prompt = SemanticPromptBuilder.build(preset: nil, customDirective: nil)

        // 1. 走默认 configProvider：未下载时产出 .degraded(.aiUnavailable)。
        let defaultInput = SemanticDecisionInput(sceneGraph: sceneGraph, prompt: prompt)
        var events: [SemanticDecisionEvent] = []
        for try await event in engine.decide(defaultInput) {
            events.append(event)
        }
        #expect(events == [.degraded(.aiUnavailable(message: MLXTextEngine.notDownloadedMessage))])

        // 2. 即使默认模型目录存在，若 input.embeddedModelConfig 覆盖为未下载模型，也应准确产出 .degraded。
        let installedDir = manager.modelDirectory(for: EmbeddedModelCatalog.qwen3_1_7B.id)
        try FileManager.default.createDirectory(at: installedDir, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"qwen3\"}".utf8).write(to: installedDir.appendingPathComponent("config.json"))
        try Data(repeating: 0xCD, count: 512).write(to: installedDir.appendingPathComponent("model.safetensors"))

        let overrideInput = SemanticDecisionInput(
            sceneGraph: sceneGraph,
            prompt: prompt,
            embeddedModelConfig: EmbeddedModelConfig(selectedModelID: EmbeddedModelCatalog.qwen3_4B.id)
        )
        var overrideEvents: [SemanticDecisionEvent] = []
        for try await event in engine.decide(overrideInput) {
            overrideEvents.append(event)
        }
        #expect(overrideEvents == [.degraded(.aiUnavailable(message: MLXTextEngine.notDownloadedMessage))])
    }

    @Test("MLXTextEngine 过滤无效节点 ID 与未授权 keep 豁免，并与 SemanticEngineRouter 决策路由无缝衔接")
    func decisionFilteringAndRouterIntegration() async throws {
        let sceneGraph = makeSampleSceneGraph()
        let parsed = CompactDecisionParser.parse("N0:p,N99:p,-F1,@T1.C2:f")

        let withoutKeep = MLXTextEngine.filterParsedDecisions(
            parsed,
            sceneGraph: sceneGraph,
            allowsExplicitKeepOverride: false
        )
        #expect(withoutKeep.map(\.nodeID) == [CandidateNodeID("N0"), CandidateNodeID("@T1.C2")])

        let withKeep = MLXTextEngine.filterParsedDecisions(
            parsed,
            sceneGraph: sceneGraph,
            allowsExplicitKeepOverride: true
        )
        #expect(withKeep.map(\.nodeID) == [CandidateNodeID("N0"), CandidateNodeID("F1"), CandidateNodeID("@T1.C2")])

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("blink-mlx-router-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let modelID = EmbeddedModelCatalog.qwen3_1_7B.id
        let manager = MLXModelManager(modelsRootURL: tempRoot)
        let modelDir = manager.modelDirectory(for: modelID)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"qwen3\"}".utf8).write(to: modelDir.appendingPathComponent("config.json"))
        try Data(repeating: 0xEF, count: 512).write(to: modelDir.appendingPathComponent("model.safetensors"))

        let engine = MLXTextEngine(
            modelManager: manager,
            configProvider: { EmbeddedModelConfig(selectedModelID: modelID) }
        )
        let router = SemanticEngineRouter(
            embeddedMLXEngine: engine,
            settingsProvider: {
                var settings = AppSettings.default
                settings.aiEnginePreference = .embeddedMLX
                return settings
            }
        )

        let resolution = await router.resolveDecisionEngine(for: nil)
        if case let .resolved(resolved) = resolution {
            #expect(resolved.id == .mlxText)
            #expect(resolved.requiresSoMImage == false)
        } else {
            Issue.record("expected SemanticEngineRouter to resolve MLXTextEngine as SemanticDecisionEngine")
        }
    }

    private func makeSampleSceneGraph() -> ScreenSceneGraph {
        let imageSize = CGSize(width: 800, height: 600)
        let cropRect = PixelRect(x: 0, y: 0, width: 800, height: 600)
        let textID = CandidateNodeID("N0")
        let faceID = CandidateNodeID("F1")
        let colID = CandidateNodeID("@T1.C2")

        let textNode = RedactionCandidateNode(
            id: textID,
            kind: .textSpan,
            surfaceText: "张三",
            regionRole: .main,
            structuralContext: .plain(tier: .body),
            lineIndex: 0,
            textRange: nil,
            resolvedRegions: [PixelRect(x: 20, y: 20, width: 60, height: 24)],
            referenceLineHeight: 24,
            defaultFastEnabled: false
        )
        let faceNode = RedactionCandidateNode(
            id: faceID,
            kind: .faceAnchor,
            surfaceText: "left_avatar",
            regionRole: .main,
            structuralContext: .visual(roleDescription: "left_avatar", nearbyText: "张三"),
            lineIndex: nil,
            textRange: nil,
            resolvedRegions: [PixelRect(x: 10, y: 80, width: 48, height: 48)],
            referenceLineHeight: 0,
            defaultFastEnabled: true
        )
        let tableColumn = TableColumnDescriptor(
            columnID: colID,
            columnIndex: 2,
            headerTitle: "金额",
            cellNodeIDs: [textID]
        )

        return ScreenSceneGraph(
            imageSize: imageSize,
            cropRect: cropRect,
            regions: [
                ScreenRegion(
                    id: "R1",
                    role: .main,
                    bounds: cropRect,
                    blocks: [.paragraph(lineIndices: [0], tier: .body)],
                    standaloneVisualIDs: [faceID]
                ),
            ],
            maskedLines: [NumberedLine(index: 0, text: "联系人：张三")],
            candidateSpansByLine: [0: [textID]],
            candidatesByID: [textID: textNode, faceID: faceNode],
            tableColumnsByID: [colID: tableColumn]
        )
    }
}
