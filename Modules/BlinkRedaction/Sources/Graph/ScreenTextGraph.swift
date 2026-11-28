import CoreGraphics
import Foundation
import BlinkCore

// MARK: - 纯文本空间关系图节点与边标识

/// 空间关系图节点唯一标识（与具体业务敏感度无关）。
public struct GraphNodeID: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let value: Int

    public init(_ value: Int) {
        self.value = value
    }

    public static func < (lhs: GraphNodeID, rhs: GraphNodeID) -> Bool {
        lhs.value < rhs.value
    }

    public var description: String {
        "G\(value)"
    }
}

/// 四向空间关系方向（附带同一 OCR 行显式标点切出的 `inlineRight`）。
public enum EdgeDirection: String, Sendable, Hashable, Codable {
    /// 同一 OCR 行内由显式冒号分隔符切出的紧邻右侧片段。
    case inlineRight
    case right
    case left
    case down
    case up

    /// 对应的反方向。
    public var opposite: EdgeDirection {
        switch self {
        case .inlineRight: .left
        case .right: .left
        case .left: .right
        case .down: .up
        case .up: .down
        }
    }
}

// MARK: - 纯视觉排版属性（零内容分析）

/// 节点的纯视觉排版样式特征，由像素采样或默认兜底生成。
public struct NodeTypography: Sendable, Hashable {
    /// 文本前景色相对局部背景色的亮度对比度 `[0, 1]`（越大越醒目，浅灰标签通常偏低）。
    public let contrast: Float
    /// 局部背景亮度 `[0, 1]`。
    public let backgroundLuminance: Float
    /// 量化后的局部背景色桶标识，用于判断两个节点是否位于同一底色容器（如侧栏/卡片/气泡/表头底）。
    public let backgroundBucket: Int
    /// 是否由真实像素采样得出（无位图单测时为 `false`）。
    public let isSampled: Bool

    public init(
        contrast: Float = 0.75,
        backgroundLuminance: Float = 0.95,
        backgroundBucket: Int = 0,
        isSampled: Bool = false
    ) {
        self.contrast = min(max(contrast, 0), 1)
        self.backgroundLuminance = min(max(backgroundLuminance, 0), 1)
        self.backgroundBucket = backgroundBucket
        self.isSampled = isSampled
    }

    public static let `default` = NodeTypography()
}

/// 物理切段后的文本片段元数据，指向原始 `OCRLine` 的精确字符区间。
public struct TextFragment: Sendable, Hashable {
    public let lineIndex: Int
    public let range: Range<String.Index>
    public let text: String
    /// Vision 原生标题标记（直接透传自 `OCRLine.isTitle`）。
    public let isVisionTitle: Bool
    /// Vision 原生换行延续提示（直接透传自 `OCRLine.shouldWrapToNextLine`）。
    public let shouldWrapToNextLine: Bool?
    /// 若该片段由同行显式分隔符切出且位于分隔符前，记录其尾部冒号等分隔符原始区间（含分隔符，便于保护区间扣除）。
    public let delimiterEndIndex: String.Index?

    public init(
        lineIndex: Int,
        range: Range<String.Index>,
        text: String,
        isVisionTitle: Bool = false,
        shouldWrapToNextLine: Bool? = nil,
        delimiterEndIndex: String.Index? = nil
    ) {
        self.lineIndex = lineIndex
        self.range = range
        self.text = text
        self.isVisionTitle = isVisionTitle
        self.shouldWrapToNextLine = shouldWrapToNextLine
        self.delimiterEndIndex = delimiterEndIndex
    }

    /// 节点是否以冒号类显式分隔符结尾。
    public var endsWithDelimiter: Bool {
        if delimiterEndIndex != nil { return true }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.hasSuffix(":") || trimmed.hasSuffix("：")
    }
}

/// 视觉目标节点种类（人脸/头像/二维码条码）。
public enum VisualNodeKind: String, Sendable, Hashable, Codable {
    case face
    case barcode
}

/// 空间关系图节点内容载荷。
public enum TextGraphNodeKind: Sendable, Hashable {
    case text(TextFragment)
    case visual(kind: VisualNodeKind, detectionIndex: Int)
}

/// 纯文本空间关系图节点（零业务词表、零正则、零敏感度判断）。
public struct TextGraphNode: Sendable, Hashable, Identifiable {
    public let id: GraphNodeID
    public let kind: TextGraphNodeKind
    public let bounds: PixelRect
    public let lineHeight: CGFloat
    public let typography: NodeTypography

    public init(
        id: GraphNodeID,
        kind: TextGraphNodeKind,
        bounds: PixelRect,
        lineHeight: CGFloat,
        typography: NodeTypography = .default
    ) {
        self.id = id
        self.kind = kind
        self.bounds = bounds
        self.lineHeight = lineHeight
        self.typography = typography
    }

    public var textFragment: TextFragment? {
        if case let .text(fragment) = kind {
            return fragment
        }
        return nil
    }

    public var text: String? {
        textFragment?.text
    }

    public var isVisual: Bool {
        if case .visual = kind { return true }
        return false
    }
}

// MARK: - 纯空间紧密度边

/// 边的纯几何与排版特征（供上层灵活决定递归终止条件）。
public struct SpatialEdgeFeatures: Sendable, Hashable {
    /// 规范化间距（水平间距 / 字宽 或 垂直间距 / 行高）。
    public let gapRatio: Float
    /// 方向对齐度 `[0, 1]`（左右边看 Y 重叠，上下边看左对齐或 X 重叠）。
    public let alignmentScore: Float
    /// 字高与视觉样式是否一致（强续行与同列数据信号）。
    public let sameTypography: Bool
    /// 源节点字色是否明显浅于目标节点（无冒号浅灰标签 → 深色值信号）。
    public let mutedToPrimaryContrast: Bool
    /// 是否跨越分隔线、大空白栏沟或不同底色容器。
    public let crossesBarrier: Bool
    /// 源节点是否以冒号类显式分隔符结尾。
    public let endsWithDelimiter: Bool

    public init(
        gapRatio: Float,
        alignmentScore: Float,
        sameTypography: Bool,
        mutedToPrimaryContrast: Bool,
        crossesBarrier: Bool,
        endsWithDelimiter: Bool
    ) {
        self.gapRatio = gapRatio
        self.alignmentScore = min(max(alignmentScore, 0), 1)
        self.sameTypography = sameTypography
        self.mutedToPrimaryContrast = mutedToPrimaryContrast
        self.crossesBarrier = crossesBarrier
        self.endsWithDelimiter = endsWithDelimiter
    }
}

/// 纯空间四向带权边。
public struct SpatialEdge: Sendable, Hashable {
    public let from: GraphNodeID
    public let to: GraphNodeID
    public let direction: EdgeDirection
    /// 空间与排版紧密度 `[0, 1]`，越大表示排版耦合越紧密。
    public let weight: Float
    public let features: SpatialEdgeFeatures

    public init(
        from: GraphNodeID,
        to: GraphNodeID,
        direction: EdgeDirection,
        weight: Float,
        features: SpatialEdgeFeatures
    ) {
        self.from = from
        self.to = to
        self.direction = direction
        self.weight = min(max(weight, 0), 1)
        self.features = features
    }
}

// MARK: - 空间分区与跨行缝合链

/// 通过剪断弱边得到的独立空间分区（如顶栏、侧边栏、独立卡片、主内容区）。
public struct GraphCluster: Sendable, Hashable, Identifiable {
    public let id: Int
    public let nodeIDs: [GraphNodeID]
    public let bounds: PixelRect

    public init(id: Int, nodeIDs: [GraphNodeID], bounds: PixelRect) {
        self.id = id
        self.nodeIDs = nodeIDs
        self.bounds = bounds
    }
}

/// 逻辑文本中的片段到物理节点的反向映射条目。
public struct StitchedSourceSegment: Sendable, Hashable {
    public let logicalRange: Range<String.Index>
    public let nodeID: GraphNodeID

    public init(logicalRange: Range<String.Index>, nodeID: GraphNodeID) {
        self.logicalRange = logicalRange
        self.nodeID = nodeID
    }
}

/// 沿紧密度边拼接而成的逻辑连续文本，支持任意子区间 O(1) 反投影回原图 1~N 个精确像素框。
public struct StitchedTextSpan: Sendable, Hashable {
    public let nodeIDs: [GraphNodeID]
    public let logicalText: String
    public let sourceMap: [StitchedSourceSegment]

    public init(
        nodeIDs: [GraphNodeID],
        logicalText: String,
        sourceMap: [StitchedSourceSegment]
    ) {
        self.nodeIDs = nodeIDs
        self.logicalText = logicalText
        self.sourceMap = sourceMap
    }

    /// 将 `logicalText` 上的字符范围精准反投影为原始 `OCRLine` 的行内范围列表（跨行时自动拆分为多行区间）。
    public func lineSpans(
        for logicalRange: Range<String.Index>,
        in graph: ScreenTextGraph,
        ocrLinesByIndex: [Int: OCRLine]
    ) -> [LineSpan] {
        guard !logicalRange.isEmpty,
              logicalRange.lowerBound >= logicalText.startIndex,
              logicalRange.upperBound <= logicalText.endIndex
        else {
            return []
        }

        var result: [LineSpan] = []
        for segment in sourceMap {
            let overlapLower = max(logicalRange.lowerBound, segment.logicalRange.lowerBound)
            let overlapUpper = min(logicalRange.upperBound, segment.logicalRange.upperBound)
            guard overlapLower < overlapUpper else { continue }

            guard let node = graph.nodes[segment.nodeID],
                  let fragment = node.textFragment,
                  let line = ocrLinesByIndex[fragment.lineIndex]
            else {
                continue
            }

            let startOffset = logicalText.distance(from: segment.logicalRange.lowerBound, to: overlapLower)
            let endOffset = logicalText.distance(from: segment.logicalRange.lowerBound, to: overlapUpper)
            guard let mappedStart = line.text.index(fragment.range.lowerBound, offsetBy: startOffset, limitedBy: fragment.range.upperBound),
                  let mappedEnd = line.text.index(fragment.range.lowerBound, offsetBy: endOffset, limitedBy: fragment.range.upperBound),
                  mappedStart < mappedEnd
            else {
                continue
            }

            result.append(LineSpan(lineIndex: fragment.lineIndex, range: mappedStart ..< mappedEnd))
        }
        return result
    }

    /// 将 `logicalText` 上的字符范围直接反投影为原图规范像素框集合。
    public func pixelRects(
        for logicalRange: Range<String.Index>,
        in graph: ScreenTextGraph,
        ocrLinesByIndex: [Int: OCRLine]
    ) -> [PixelRect] {
        let spans = lineSpans(for: logicalRange, in: graph, ocrLinesByIndex: ocrLinesByIndex)
        var rects: [PixelRect] = []
        for span in spans {
            guard let line = ocrLinesByIndex[span.lineIndex] else { continue }
            rects.append(contentsOf: line.pixelRects(for: span.range).filter { !$0.isEmpty })
        }
        return rects
    }

    /// 反投影整个缝合链对应的所有节点原始像素框。
    public func allPixelRects(in graph: ScreenTextGraph) -> [PixelRect] {
        nodeIDs.compactMap { graph.nodes[$0]?.bounds }.filter { !$0.isEmpty }
    }
}

// MARK: - 纯文本空间关系图主体

/// 纯文本空间关系图：只记录物理节点、排版样式与四向紧密度边，零内容分析，一次构建可跨规则与 AI 复用。
public struct ScreenTextGraph: Sendable, Hashable {
    public let imageSize: CGSize
    public let cropRect: PixelRect
    /// 全局节点字典。
    public let nodes: [GraphNodeID: TextGraphNode]
    /// 按阅读顺序排列的全部节点 ID。
    public let orderedNodeIDs: [GraphNodeID]
    /// 每个节点的出边列表（已按 `weight` 降序排列）。
    public let outgoingEdges: [GraphNodeID: [SpatialEdge]]
    /// 每个节点的入边列表（已按 `weight` 降序排列，便于反向最紧回溯）。
    public let incomingEdges: [GraphNodeID: [SpatialEdge]]
    /// 弱边剪枝后的独立空间分区（已按阅读顺序排列）。
    public let clusters: [GraphCluster]
    /// 节点到所属分区 ID 的 O(1) 映射。
    public let clusterByNodeID: [GraphNodeID: Int]
    /// 视觉行聚类：每个节点对应的视觉行索引（同基线文本共享行号）。
    public let visualRowByNodeID: [GraphNodeID: Int]
    /// 整图中位行高（像素）。
    public let medianLineHeight: CGFloat

    public init(
        imageSize: CGSize,
        cropRect: PixelRect,
        nodes: [GraphNodeID: TextGraphNode],
        orderedNodeIDs: [GraphNodeID],
        outgoingEdges: [GraphNodeID: [SpatialEdge]],
        incomingEdges: [GraphNodeID: [SpatialEdge]],
        clusters: [GraphCluster],
        clusterByNodeID: [GraphNodeID: Int],
        visualRowByNodeID: [GraphNodeID: Int],
        medianLineHeight: CGFloat
    ) {
        self.imageSize = imageSize
        self.cropRect = cropRect
        self.nodes = nodes
        self.orderedNodeIDs = orderedNodeIDs
        self.outgoingEdges = outgoingEdges
        self.incomingEdges = incomingEdges
        self.clusters = clusters
        self.clusterByNodeID = clusterByNodeID
        self.visualRowByNodeID = visualRowByNodeID
        self.medianLineHeight = medianLineHeight
    }

    /// 返回指定节点在某方向上最紧的出边。
    public func tightestEdge(from nodeID: GraphNodeID, direction: EdgeDirection) -> SpatialEdge? {
        outgoingEdges[nodeID]?.first { $0.direction == direction }
    }

    /// 返回指定节点全部出边中满足方向集合的最紧边。
    public func tightestEdge(from nodeID: GraphNodeID, directions: Set<EdgeDirection>) -> SpatialEdge? {
        outgoingEdges[nodeID]?.first { directions.contains($0.direction) }
    }

    /// 返回指向指定节点的最紧入边（支持按源边方向过滤，如 `.inlineRight` / `.right` / `.down`）。
    public func tightestIncomingEdge(to nodeID: GraphNodeID, directions: Set<EdgeDirection>? = nil) -> SpatialEdge? {
        guard let edges = incomingEdges[nodeID] else { return nil }
        guard let directions else { return edges.first }
        return edges.first { directions.contains($0.direction) }
    }
}
