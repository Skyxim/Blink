import Foundation
import BlinkCanvas
import BlinkCore
import BlinkRedaction
import Observation

/// 辅助窗口打码与 OCR 会话状态模型，连接 `CaptureDocument` 与 `RedactionPipeline`。
@MainActor
@Observable
public final class RedactionSessionModel {
    public let document: CaptureDocument

    @ObservationIgnored
    private let pipeline: any RedactionPipeline
    @ObservationIgnored
    private let settingsStore: UserDefaultsSettingsStore
    @ObservationIgnored
    public let presetStore: PromptPresetStore
    @ObservationIgnored
    private let semanticRouter: SemanticEngineRouter?

    /// 最近一次 OCR 识别结构化结果。
    public private(set) var ocrResult: OCRResult?
    /// 最近一次 OCR 的文本块，供侧栏逐块勾选与复制。
    public private(set) var ocrBlocks: [OCRTextBlock] = []
    /// 当前勾选的 OCR 文本块 ID。
    public private(set) var selectedOCRBlockIDs: Set<Int> = []
    /// 供右侧栏校对编辑与一键复制的 OCR 文本。
    public var editableOCRText: String = ""

    /// 当前会话合并后的全部打码建议（快速通道 + 语义通道）。
    public private(set) var suggestions: [RedactionSuggestion] = []

    /// 当前选中的 Prompt 预设 ID。
    public var selectedPresetID: UUID?
    /// 本次重跑附加的临时自定义自然语言指令。
    public var customDirective: String = ""

    /// 当前生效语义引擎展示名称（由 `SemanticEngineRouter` 动态解析）。
    public private(set) var activeEngineDisplayName: String = "快速通道"
    /// 当前生效语义引擎标识。
    public private(set) var activeEngineID: EngineID?
    /// 当前活动引擎是否已就绪执行 AI 语义审查。
    public private(set) var isSemanticEngineReady: Bool = false

    /// 当前生效引擎是否会向外部/配置 API 发送内容（OpenAI 兼容或云端决策 API）。
    public var usesConfiguredAPIBackend: Bool {
        switch activeEngineID {
        case .openAICompatible, .openAIDecisions, .geminiDecisions:
            true
        default:
            false
        }
    }

    /// 状态反馈字段。
    public private(set) var isRunningRedaction: Bool = false
    public private(set) var isRunningOCR: Bool = false
    public private(set) var stageMessage: String?
    public private(set) var degradeMessages: [String] = []
    public private(set) var isDeviceNotEligibleDegrade: Bool = false
    public private(set) var skippedLineIndices: [Int] = []
    public private(set) var unlocatedFindings: [SemanticFinding] = []
    public private(set) var lastSummary: RedactionSummary?

    @ObservationIgnored
    private var activeRedactionTask: Task<Void, Never>?
    @ObservationIgnored
    private var activeOCRTask: Task<Void, Never>?
    @ObservationIgnored
    private var engineProbeTask: Task<Void, Never>?
    /// 每次启动/取消打码都会递增；旧任务即使晚到回调，也不得覆盖当前任务状态。
    @ObservationIgnored
    private var redactionGeneration: UInt = 0
    @ObservationIgnored
    private var ocrGeneration: UInt = 0

    public init(
        document: CaptureDocument,
        pipeline: any RedactionPipeline,
        settingsStore: UserDefaultsSettingsStore,
        presetStore: PromptPresetStore,
        semanticRouter: SemanticEngineRouter? = nil,
        initialOCR: OCRResult? = nil,
        initialSuggestions: [RedactionSuggestion] = [],
        initialPresetID: UUID? = nil,
        initialDirective: String? = nil
    ) {
        self.document = document
        self.pipeline = pipeline
        self.settingsStore = settingsStore
        self.presetStore = presetStore
        self.semanticRouter = semanticRouter
        self.ocrResult = initialOCR
        self.ocrBlocks = initialOCR?.blocks ?? []
        self.selectedOCRBlockIDs = Set(self.ocrBlocks.map(\.id))
        self.editableOCRText = initialOCR?.plainText ?? ""
        self.selectedPresetID = initialPresetID ?? settingsStore.settings.selectedPresetID ?? presetStore.presets.first?.id
        self.customDirective = initialDirective ?? ""

        if !initialSuggestions.isEmpty {
            self.suggestions = initialSuggestions
        } else {
            // 若文档已携带来自快捷截屏的建议打码项，则自动重建侧栏建议清单。
            self.suggestions = document.redactions.compactMap { item in
                guard let sid = item.suggestionID,
                      let category = item.category,
                      let source = item.source
                else {
                    return nil
                }
                return RedactionSuggestion(
                    id: sid,
                    regions: item.regions,
                    category: category,
                    source: source,
                    style: item.style,
                    reason: item.reason,
                    isEnabled: item.isEnabled
                )
            }
        }

        refreshActiveEngineStatus()
    }

    /// 异步探测并更新当前语义引擎路由结果，便于辅助侧栏准确展示生效后端。
    public func refreshActiveEngineStatus() {
        engineProbeTask?.cancel()
        let probeGeneration = redactionGeneration
        let settings = settingsStore.settings
        guard settings.aiRedactionEnabled else {
            activeEngineID = nil
            activeEngineDisplayName = "仅快速通道"
            isSemanticEngineReady = false
            return
        }

        guard let router = semanticRouter else {
            activeEngineID = nil
            activeEngineDisplayName = settings.aiEnginePreference.displayName
            isSemanticEngineReady = true
            return
        }

        let preference = settings.aiEnginePreference
        engineProbeTask = Task { [weak self] in
            let decisionResolution = await router.resolveDecisionEngine(for: nil)
            guard !Task.isCancelled, let self, self.redactionGeneration == probeGeneration else { return }

            switch decisionResolution {
            case let .resolved(engine):
                self.activeEngineID = engine.id
                self.activeEngineDisplayName = engine.id.localizedDisplayName
                self.isSemanticEngineReady = true
            case let .unavailable(reason):
                if preference != .decisionsAPI,
                   case let .resolved(legacyEngine) = await router.resolveEngine(for: nil)
                {
                    guard !Task.isCancelled, self.redactionGeneration == probeGeneration else { return }
                    self.activeEngineID = legacyEngine.id
                    self.activeEngineDisplayName = legacyEngine.id.localizedDisplayName
                    self.isSemanticEngineReady = true
                    return
                }
                guard !Task.isCancelled, self.redactionGeneration == probeGeneration else { return }
                self.activeEngineID = nil
                if case .deviceNotEligible = reason {
                    self.activeEngineDisplayName = "快速通道守护中"
                } else {
                    self.activeEngineDisplayName = "仅快速通道"
                }
                self.isSemanticEngineReady = false
            }
        }
    }

    /// 执行或重跑打码管线；`skipFastChannel = true` 时复用 OCR 缓存仅重跑语义通道，保留快速通道与用户手动勾选状态。
    public func runRedaction(skipFastChannel: Bool = false) {
        activeRedactionTask?.cancel()
        redactionGeneration &+= 1
        let generation = redactionGeneration
        refreshActiveEngineStatus()

        let preservedFastSuggestions: [RedactionSuggestion] = skipFastChannel
            ? suggestions.filter { !$0.source.isSemantic }
            : []

        let activePreset = presetStore.presets.first { $0.id == selectedPresetID }
        let trimmedDirective = customDirective.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDirective = trimmedDirective.isEmpty ? nil : trimmedDirective

        var config = RedactionConfig(settings: settingsStore.settings)
        if skipFastChannel {
            // 用户在辅助窗口显式点击“重跑 AI 打码”时确保开启语义通道。
            config.enableSemanticAI = true
        }

        let request = RedactionRequest(
            documentID: document.id,
            image: document.frame.image,
            cropRect: document.cropRect,
            config: config,
            preset: activePreset,
            customDirective: effectiveDirective,
            skipFastChannel: skipFastChannel
        )

        isRunningRedaction = true
        stageMessage = skipFastChannel ? "正在复用 OCR 缓存执行 AI 语义打码…" : "正在执行快速通道与 AI 隐私分析…"
        degradeMessages = []
        isDeviceNotEligibleDegrade = false
        skippedLineIndices = []
        unlocatedFindings = []

        var fastBatch = preservedFastSuggestions
        var semanticBatch: [RedactionSuggestion] = []

        activeRedactionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.redactionGeneration == generation {
                    self.isRunningRedaction = false
                }
            }

            do {
                for try await event in self.pipeline.run(request) {
                    guard !Task.isCancelled, self.redactionGeneration == generation else { return }

                    switch event {
                    case let .ocrCompleted(result):
                        self.syncOCRResult(result)
                        self.stageMessage = config.enableSemanticAI ? "OCR 完成，AI 语义分析中…" : "OCR 与规则检测完成"

                    case let .suggestions(batch, stage):
                        switch stage {
                        case .fast:
                            fastBatch = batch
                        case .semantic:
                            semanticBatch.append(contentsOf: batch)
                        }
                        let combined = Self.deduplicate(fastBatch + semanticBatch)
                        self.suggestions = combined
                        self.document.apply(.replaceSuggestions(combined))

                    case let .skippedLines(indices, reason):
                        let merged = Set(self.skippedLineIndices).union(indices)
                        self.skippedLineIndices = merged.sorted()
                        if !self.degradeMessages.contains(reason) {
                            self.degradeMessages.append(reason)
                        }

                    case let .degraded(reason):
                        if case .deviceNotEligible = reason {
                            self.isDeviceNotEligibleDegrade = true
                        } else {
                            let message = reason.localizedMessage
                            if !self.degradeMessages.contains(message) {
                                self.degradeMessages.append(message)
                            }
                        }

                    case let .finished(summary):
                        self.lastSummary = summary
                        if !summary.skippedLineIndices.isEmpty {
                            self.skippedLineIndices = summary.skippedLineIndices
                        }
                        self.unlocatedFindings = summary.unlocatedFindings

                        // 若本轮重跑无新增语义建议且跳过快速通道，仍同步最终合并集合确保清理旧语义项。
                        if skipFastChannel, semanticBatch.isEmpty {
                            let combined = Self.deduplicate(fastBatch)
                            self.suggestions = combined
                            self.document.apply(.replaceSuggestions(combined))
                        }

                        if self.suggestions.isEmpty, self.degradeMessages.isEmpty {
                            self.stageMessage = "未发现敏感内容"
                        } else {
                            self.stageMessage = "检测完成（共 \(self.suggestions.count) 项，耗时 \(summary.durationMilliseconds) ms）"
                        }
                    }
                }
            } catch is CancellationError {
                if self.redactionGeneration == generation {
                    self.stageMessage = "已取消分析"
                }
            } catch {
                guard self.redactionGeneration == generation else { return }
                BlinkLog.ui.error("assistant redaction pipeline failed: \(error.localizedDescription)")
                self.degradeMessages.append("打码分析失败：\(error.localizedDescription)")
                self.stageMessage = nil
            }
        }
    }

    /// 独立执行结构化 OCR，供 OCR 页签按块选择与复制。
    public func runOCR() {
        activeOCRTask?.cancel()
        ocrGeneration &+= 1
        let generation = ocrGeneration
        isRunningOCR = true

        let image = document.frame.image
        let cropRect = document.cropRect
        let pipelineRef = pipeline

        activeOCRTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.ocrGeneration == generation {
                    self.isRunningOCR = false
                }
            }
            do {
                let result: OCRResult
                if let defaultPipeline = pipelineRef as? DefaultRedactionPipeline {
                    result = try await defaultPipeline.recognize(in: image, cropRect: cropRect)
                } else {
                    result = try await VisionOCRService().recognize(
                        in: image,
                        cropRect: cropRect,
                        languages: ["zh-Hans", "zh-Hant", "en-US"],
                        usesLanguageCorrection: true
                    )
                }
                guard !Task.isCancelled, self.ocrGeneration == generation else { return }
                self.syncOCRResult(result)
                if self.editableOCRText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.stageMessage = "未识别到文字"
                } else {
                    self.stageMessage = "文字识别完成"
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.ocrGeneration == generation else { return }
                BlinkLog.ui.error("assistant ocr failed: \(error.localizedDescription)")
                self.degradeMessages.append("文字识别失败：\(error.localizedDescription)")
            }
        }
    }

    /// 当前勾选块按 OCR 阅读顺序拼接后的文本。
    public var selectedOCRText: String {
        ocrBlocks
            .filter { selectedOCRBlockIDs.contains($0.id) }
            .map(\.text)
            .joined(separator: "\n")
    }

    /// 同步 OCR 结果到块列表与正文编辑区；新结果默认全选。
    private func syncOCRResult(_ result: OCRResult) {
        ocrResult = result
        ocrBlocks = result.blocks
        selectedOCRBlockIDs = Set(ocrBlocks.map(\.id))
        editableOCRText = result.plainText
    }

    /// 切换单个 OCR 块的勾选状态。
    public func toggleOCRBlock(_ blockID: Int) {
        guard ocrBlocks.contains(where: { $0.id == blockID }) else { return }
        if selectedOCRBlockIDs.contains(blockID) {
            selectedOCRBlockIDs.remove(blockID)
        } else {
            selectedOCRBlockIDs.insert(blockID)
        }
    }

    /// 查询指定 OCR 块是否处于勾选状态。
    public func isOCRBlockSelected(_ blockID: Int) -> Bool {
        selectedOCRBlockIDs.contains(blockID)
    }

    /// 勾选全部 OCR 块。
    public func selectAllOCRBlocks() {
        selectedOCRBlockIDs = Set(ocrBlocks.map(\.id))
    }

    /// 清空 OCR 块勾选。
    public func deselectAllOCRBlocks() {
        selectedOCRBlockIDs.removeAll()
    }

    /// 切换指定建议的打码启用状态（经由 `DocumentEdit` 写入，支持撤销且跨重跑保留）。
    public func toggleSuggestion(_ suggestionID: SuggestionID) {
        guard let item = document.redaction(for: suggestionID) else { return }
        document.apply(.setRedactionEnabled(item.id, !item.isEnabled))
    }

    /// 批量设置全部建议的启用状态（供侧栏「全选 / 全不选」按钮使用）。
    public func setAllSuggestionsEnabled(_ enabled: Bool) {
        for suggestion in suggestions {
            guard let item = document.redaction(for: suggestion.id),
                  item.isEnabled != enabled
            else {
                continue
            }
            document.apply(.setRedactionEnabled(item.id, enabled))
        }
    }

    /// 查询指定建议在当前文档中的实时启用状态。
    public func isSuggestionEnabled(_ suggestionID: SuggestionID) -> Bool {
        document.redaction(for: suggestionID)?.isEnabled ?? false
    }

    /// 修改指定建议的打码样式（纯色块 / 马赛克 / 高斯模糊）。
    public func setSuggestionStyle(_ suggestionID: SuggestionID, style: RedactionStyle) {
        guard let item = document.redaction(for: suggestionID) else { return }
        document.apply(.setRedactionStyle(item.id, style))
    }

    /// 查询指定建议当前的打码样式。
    public func styleForSuggestion(_ suggestionID: SuggestionID) -> RedactionStyle {
        document.redaction(for: suggestionID)?.style ?? settingsStore.settings.defaultRedactionStyle
    }

    /// 更新悬停高亮的打码建议，实时同步到左侧 `CanvasView`。
    public func setHighlightedSuggestion(_ suggestionID: SuggestionID?) {
        document.highlightedSuggestionID = suggestionID
    }

    /// 将当前预设与临时指令另存为新的用户 Prompt 预设模板。
    @discardableResult
    public func saveCurrentDirectiveAsPreset(name: String) -> PromptPreset? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }

        let basePreset = presetStore.presets.first { $0.id == selectedPresetID }
        let directive = customDirective.trimmingCharacters(in: .whitespacesAndNewlines)

        let combinedBody: String
        if let baseBody = basePreset?.body, !baseBody.isEmpty, !directive.isEmpty {
            combinedBody = "\(baseBody)\n额外要求：\(directive)"
        } else if !directive.isEmpty {
            combinedBody = directive
        } else {
            combinedBody = basePreset?.body ?? ""
        }

        let categories = basePreset?.categories ?? [.personName, .phone, .email, .credential, .custom]
        let created = PromptPreset(
            name: trimmedName,
            body: combinedBody,
            categories: categories,
            isBuiltIn: false
        )
        presetStore.add(created)
        selectedPresetID = created.id
        customDirective = ""
        stageMessage = "已保存预设「\(trimmedName)」"
        return created
    }

    /// 取消进行中的打码与 OCR 任务。
    public func cancel() {
        activeRedactionTask?.cancel()
        activeRedactionTask = nil
        activeOCRTask?.cancel()
        activeOCRTask = nil
        engineProbeTask?.cancel()
        engineProbeTask = nil
        redactionGeneration &+= 1
        ocrGeneration &+= 1
        isRunningRedaction = false
        isRunningOCR = false
    }

    private static func deduplicate(_ list: [RedactionSuggestion]) -> [RedactionSuggestion] {
        // 语义阶段后到的同 ID 项代表纠偏/取消，必须覆盖先到的快速通道元数据。
        var indexByID: [SuggestionID: Int] = [:]
        var result: [RedactionSuggestion] = []
        result.reserveCapacity(list.count)
        for item in list {
            if let index = indexByID[item.id] {
                result[index] = item
            } else {
                indexByID[item.id] = result.count
                result.append(item)
            }
        }
        return result
    }
}
