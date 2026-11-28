import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 候选节点唯一标识

/// 屏幕场景图中的候选节点类别。
public enum CandidateKind: String, Sendable, Hashable, Codable {
    /// 细粒度文本候选片段（`N0`, `N1`, ...）。
    case textSpan
    /// 人脸或聊天头像锚点（`F1`, `F2`, ...）。
    case faceAnchor
    /// 二维码或条码锚点（`B1`, `B2`, ...）。
    case barcodeAnchor
    /// 非人脸卡通头像或图形槽位候选（`G1`, `G2`, ...）。
    case graphicAnchor
    /// 二维表格列级快捷引用（`@T1.C3`）。
    case tableColumn
}

/// 统一的候选节点唯一标识符（`N0` / `F1` / `B1` / `G1` / `@T1.C3`）。
public struct CandidateNodeID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String {
        rawValue
    }
}

// MARK: - 版面语义角色

/// 截图划分出的宏观界面功能区域角色。
public enum RegionRole: String, Sendable, Hashable, Codable {
    case header
    case sidebar
    case main
    case inspector
    case footer
}

/// 文本行字号与视觉层级。
public enum TypographyTier: String, Sendable, Hashable, Codable {
    case title
    case body
    case meta
}

/// 即时通讯聊天气泡的归属角色。
public enum ChatRole: String, Sendable, Hashable, Codable {
    /// 靠左对齐的对方发言气泡。
    case incomingLeft
    /// 靠右对齐的本人发言气泡。
    case outgoingRight
    /// 居中对齐的系统时间戳或提示。
    case systemCenter
}

/// 候选节点所处的局部结构上下文摘要（同时服务于 MCSN-Node 紧凑序列化与云端 Decisions 问题构造）。
public enum NodeStructuralContext: Sendable, Hashable {
    case plain(tier: TypographyTier)
    case chat(role: ChatRole, isSenderName: Bool, boundFaceID: CandidateNodeID?)
    case keyValue(keyLabel: String)
    case tableCell(tableID: String, columnIndex: Int, columnHeader: String, rowIndex: Int)
    case terminalOrCode
    case visual(roleDescription: String, nearbyText: String?)
}

// MARK: - 确定性候选节点（推理前已完成坐标锚定）

/// 推理前即完成坐标锚定的确定性打码候选节点。
public struct RedactionCandidateNode: Sendable, Hashable, Identifiable {
    public let id: CandidateNodeID
    public let kind: CandidateKind
    /// 候选文本内容（视觉节点为简短角色标签，如 `"left_avatar"` / `"qr_code"`）。
    public let surfaceText: String
    public let regionRole: RegionRole
    public let structuralContext: NodeStructuralContext
    /// 文本候选对应的 OCR 行索引与精确字符区间（视觉节点为 `nil`）。
    public let lineIndex: Int?
    public let textRange: Range<String.Index>?
    /// 推理前确定性求出的整图规范像素框集合（O(1) 反查数据源）。
    public let resolvedRegions: [PixelRect]
    /// 文本行高（用于合并器 15% 文本外扩；视觉节点为 0，因视觉框已按需外扩）。
    public let referenceLineHeight: CGFloat
    /// 是否已在阶段一快速通道默认打码（如 `F1` 人脸、`B1` 二维码、规则/NER 命中）。
    public let defaultFastEnabled: Bool

    public init(
        id: CandidateNodeID,
        kind: CandidateKind,
        surfaceText: String,
        regionRole: RegionRole,
        structuralContext: NodeStructuralContext,
        lineIndex: Int?,
        textRange: Range<String.Index>?,
        resolvedRegions: [PixelRect],
        referenceLineHeight: CGFloat,
        defaultFastEnabled: Bool
    ) {
        self.id = id
        self.kind = kind
        self.surfaceText = surfaceText
        self.regionRole = regionRole
        self.structuralContext = structuralContext
        self.lineIndex = lineIndex
        self.textRange = textRange
        self.resolvedRegions = resolvedRegions
        self.referenceLineHeight = referenceLineHeight
        self.defaultFastEnabled = defaultFastEnabled
    }
}

// MARK: - 结构块与屏幕场景图

/// 二维表格单列描述符（`cellNodeIDs` 强制仅包含数据行，不包含表头）。
public struct TableColumnDescriptor: Sendable, Hashable {
    public let columnID: CandidateNodeID
    public let columnIndex: Int
    public let headerTitle: String
    public let cellNodeIDs: [CandidateNodeID]

    public init(
        columnID: CandidateNodeID,
        columnIndex: Int,
        headerTitle: String,
        cellNodeIDs: [CandidateNodeID]
    ) {
        self.columnID = columnID
        self.columnIndex = columnIndex
        self.headerTitle = headerTitle
        self.cellNodeIDs = cellNodeIDs
    }
}

/// 二维数据表格结构块。
public struct TableBlock: Sendable, Hashable {
    public let tableID: String
    public let columns: [TableColumnDescriptor]
    public let rowCount: Int
    public let bounds: PixelRect

    public init(
        tableID: String,
        columns: [TableColumnDescriptor],
        rowCount: Int,
        bounds: PixelRect
    ) {
        self.tableID = tableID
        self.columns = columns
        self.rowCount = rowCount
        self.bounds = bounds
    }
}

/// 聊天气泡结构块。
public struct ChatBubbleBlock: Sendable, Hashable {
    public let role: ChatRole
    public let avatarID: CandidateNodeID?
    public let senderNodeID: CandidateNodeID?
    public let bodyLineIndices: [Int]
    public let bounds: PixelRect

    public init(
        role: ChatRole,
        avatarID: CandidateNodeID?,
        senderNodeID: CandidateNodeID?,
        bodyLineIndices: [Int],
        bounds: PixelRect
    ) {
        self.role = role
        self.avatarID = avatarID
        self.senderNodeID = senderNodeID
        self.bodyLineIndices = bodyLineIndices
        self.bounds = bounds
    }
}

/// 键值表单单行结构块。
public struct KeyValueRowBlock: Sendable, Hashable {
    public let keyText: String
    public let valueLineIndex: Int
    public let valueNodeIDs: [CandidateNodeID]
    public let bounds: PixelRect

    public init(
        keyText: String,
        valueLineIndex: Int,
        valueNodeIDs: [CandidateNodeID],
        bounds: PixelRect
    ) {
        self.keyText = keyText
        self.valueLineIndex = valueLineIndex
        self.valueNodeIDs = valueNodeIDs
        self.bounds = bounds
    }
}

/// 区域内部的结构化版面块。
public enum LayoutBlock: Sendable, Hashable {
    case paragraph(lineIndices: [Int], tier: TypographyTier)
    case chatBubble(ChatBubbleBlock)
    case keyValueRows([KeyValueRowBlock])
    case table(TableBlock)
    case terminal(lineIndices: [Int])
}

/// 宏观功能区域（如顶栏、侧边栏、主区、底栏）。
public struct ScreenRegion: Sendable, Hashable {
    public let id: String
    public let role: RegionRole
    public let bounds: PixelRect
    public let blocks: [LayoutBlock]
    public let standaloneVisualIDs: [CandidateNodeID]

    public init(
        id: String,
        role: RegionRole,
        bounds: PixelRect,
        blocks: [LayoutBlock],
        standaloneVisualIDs: [CandidateNodeID]
    ) {
        self.id = id
        self.role = role
        self.bounds = bounds
        self.blocks = blocks
        self.standaloneVisualIDs = standaloneVisualIDs
    }
}

/// 完整保留二维版面语义与确定性候选节点映射的屏幕场景图。
public struct ScreenSceneGraph: Sendable, Hashable {
    public let imageSize: CGSize
    public let cropRect: PixelRect
    public let regions: [ScreenRegion]
    /// 与 `OCRResult.lines` 索引严格一致，行内文本已完成 `⟦Rn⟧` 高敏替换。
    public let maskedLines: [NumberedLine]
    /// 每个行号包含的有序候选片段列表，用于渲染内联 `{Ni:文本}`。
    public let candidateSpansByLine: [Int: [CandidateNodeID]]
    /// 全局候选节点字典（含 `N*`、`F*`、`B*`、`G*`），支撑 O(1) 反查。
    public let candidatesByID: [CandidateNodeID: RedactionCandidateNode]
    /// 表格列级快捷索引（如 `"@T1.C4" -> TableColumnDescriptor`）。
    public let tableColumnsByID: [CandidateNodeID: TableColumnDescriptor]

    public init(
        imageSize: CGSize,
        cropRect: PixelRect,
        regions: [ScreenRegion],
        maskedLines: [NumberedLine],
        candidateSpansByLine: [Int: [CandidateNodeID]],
        candidatesByID: [CandidateNodeID: RedactionCandidateNode],
        tableColumnsByID: [CandidateNodeID: TableColumnDescriptor]
    ) {
        self.imageSize = imageSize
        self.cropRect = cropRect
        self.regions = regions
        self.maskedLines = maskedLines
        self.candidateSpansByLine = candidateSpansByLine
        self.candidatesByID = candidatesByID
        self.tableColumnsByID = tableColumnsByID
    }
}

// MARK: - 统一语义决策协议与输入输出模型

/// 经过本地高敏像素涂黑与 Set-of-Mark 角标绘制的安全图像载荷（供可选多模态/云端决策引擎消费）。
public struct PreRedactedSoMImage: Sendable, Hashable {
    public let jpegData: Data
    public let pixelSize: CGSize
    /// 本机已预先涂黑的高敏 `⟦Rn⟧` 区域数量（审计断言：确保高敏像素零外泄）。
    public let maskedHighSensitivityRegionCount: Int

    public init(
        jpegData: Data,
        pixelSize: CGSize,
        maskedHighSensitivityRegionCount: Int
    ) {
        self.jpegData = jpegData
        self.pixelSize = pixelSize
        self.maskedHighSensitivityRegionCount = maskedHighSensitivityRegionCount
    }
}

/// 置信度分层阈值策略（对概率型决策引擎与确定性标签引擎统一适用）。
public struct DecisionThresholdPolicy: Sendable, Hashable, Codable {
    /// 自动勾选打码阈值（默认 0.65；本地确定性标签命中固定记为 1.0）。
    public var autoRedactThreshold: Float = 0.65
    /// 软建议阈值（`[0.35, 0.65)` 进入辅助窗口建议列表但默认 `isEnabled = false`，供用户一键勾选）。
    public var candidateSuggestionThreshold: Float = 0.35

    public init(autoRedactThreshold: Float = 0.65, candidateSuggestionThreshold: Float = 0.35) {
        let clampedAuto = min(max(autoRedactThreshold, 0.05), 0.99)
        self.autoRedactThreshold = clampedAuto
        self.candidateSuggestionThreshold = min(max(candidateSuggestionThreshold, 0.0), clampedAuto)
    }

    public static let `default` = DecisionThresholdPolicy()
}

/// 候选节点的语义决策动作。
public enum DecisionAction: String, Sendable, Hashable, Codable {
    /// 命中敏感内容，需要打码。
    case redact
    /// 明确豁免保留（仅在用户自定义指令显式要求“保留/排除”时用于覆盖快速通道默认勾选）。
    case keep
}

/// 统一的单个节点决策结果（核心输出契约：零原文抄写、零像素坐标）。
public struct NodeDecision: Sendable, Hashable {
    public let nodeID: CandidateNodeID
    public let action: DecisionAction
    public let category: SensitiveCategory
    /// 归一化置信度 `[0.0, 1.0]`。
    public let confidence: Float
    /// 由系统根据类别与局部结构上下文自动合成的简短中文说明。
    public let shortLabel: String?

    public init(
        nodeID: CandidateNodeID,
        action: DecisionAction = .redact,
        category: SensitiveCategory,
        confidence: Float = 1.0,
        shortLabel: String? = nil
    ) {
        self.nodeID = nodeID
        self.action = action
        self.category = category
        self.confidence = min(max(confidence, 0.0), 1.0)
        self.shortLabel = shortLabel
    }
}

/// 送入任意 `SemanticDecisionEngine` 的统一结构化输入包。
public struct SemanticDecisionInput: Sendable {
    public let sceneGraph: ScreenSceneGraph
    /// 纯文本空间关系图（新架构唯一底层事实源，零内容分析）。
    public let textGraph: ScreenTextGraph?
    /// 内容分析与规则投影结果（含受保护标签、Tier A/B 预判与跨行缝合链）。
    public let ruleProjection: RuleProjectionResult?
    /// 面向云端大模型的紧凑关系还原投影（`compact` 档）。
    public let aiProjection: AIProjection?
    /// 面向端侧小模型的富语境关系还原投影（`rich` 档）。
    public let richAIProjection: AIProjection?
    public let prompt: ResolvedPrompt
    /// 是否在自定义指令中包含显式“保留/排除”语义（决定是否允许 `.keep` 动作生效）。
    public let allowsExplicitKeepOverride: Bool
    public let thresholdPolicy: DecisionThresholdPolicy
    /// 懒生成或按需提供的本机预脱敏 SoM 标注图（纯文本本地引擎无需构造，零额外开销）。
    public let somImageProvider: (@Sendable () -> PreRedactedSoMImage?)?
    public let enginePreference: AIEnginePreference?
    public let openAIConfig: OpenAICompatibleConfig?
    public let embeddedModelConfig: EmbeddedModelConfig?
    public let decisionsAPIConfig: DecisionsAPIConfig?

    public init(
        sceneGraph: ScreenSceneGraph,
        textGraph: ScreenTextGraph? = nil,
        ruleProjection: RuleProjectionResult? = nil,
        aiProjection: AIProjection? = nil,
        richAIProjection: AIProjection? = nil,
        prompt: ResolvedPrompt,
        allowsExplicitKeepOverride: Bool = false,
        thresholdPolicy: DecisionThresholdPolicy = .default,
        somImageProvider: (@Sendable () -> PreRedactedSoMImage?)? = nil,
        enginePreference: AIEnginePreference? = nil,
        openAIConfig: OpenAICompatibleConfig? = nil,
        embeddedModelConfig: EmbeddedModelConfig? = nil,
        decisionsAPIConfig: DecisionsAPIConfig? = nil
    ) {
        self.sceneGraph = sceneGraph
        self.textGraph = textGraph
        self.ruleProjection = ruleProjection
        self.aiProjection = aiProjection
        self.richAIProjection = richAIProjection
        self.prompt = prompt
        self.allowsExplicitKeepOverride = allowsExplicitKeepOverride
        self.thresholdPolicy = thresholdPolicy
        self.somImageProvider = somImageProvider
        self.enginePreference = enginePreference
        self.openAIConfig = openAIConfig
        self.embeddedModelConfig = embeddedModelConfig
        self.decisionsAPIConfig = decisionsAPIConfig
    }

    /// 检测用户临时指令或预设正文是否显式包含“保留/排除/不打码”意图。
    public static func detectsExplicitKeepDirective(in prompt: ResolvedPrompt) -> Bool {
        let combined = [prompt.customDirective, prompt.presetBody]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        guard !combined.isEmpty else { return false }

        let keepMarkers = [
            "保留",
            "不打码",
            "不要打码",
            "别打码",
            "无需打码",
            "不用打码",
            "除了",
            "排除",
            "忽略我",
            "只打码",
            "仅打码",
            "keep",
            "preserve",
            "exclude",
            "don't redact",
            "do not redact",
            "except",
        ]
        return keepMarkers.contains { combined.contains($0) }
    }
}

/// 统一语义决策引擎的流式事件。
public enum SemanticDecisionEvent: Sendable, Equatable {
    case decisions([NodeDecision])
    /// 新架构分组 JSON 决策信封（由主管线统一送入 `DecisionVerifier` 与同屏传播）。
    case envelope(ParsedDecisionEnvelope)
    case skippedNodeIDs([CandidateNodeID], reason: String)
    case degraded(DegradeReason)
}

/// 统一语义决策引擎协议（所有本地与可选云端实现平级可插拔）。
public protocol SemanticDecisionEngine: Sendable {
    var id: EngineID { get }
    var requiresSoMImage: Bool { get }
    func detailedAvailability() async -> DetailedEngineAvailability
    func prewarm() async
    func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error>
}

public extension SemanticDecisionEngine {
    var requiresSoMImage: Bool { false }
}
