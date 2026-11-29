import CoreGraphics
import Foundation
import BlinkCore

/// 纯文本空间关系图构建器（零内容分析）：
/// 仅依据 OCR 几何坐标、纯标点切段与可选轻量排版像素采样，构建四向带权空间关系图与弱边剪枝分区。
public enum ScreenTextGraphBuilder {
    /// 弱边剪枝默认阈值：低于该权重的边在分区聚类时断开（用于隔离侧栏、卡片与大栏沟）。
    public static let defaultClusterCutThreshold: Float = 0.32

    public static func build(
        ocrLines: [OCRLine],
        visualDetections: [VisualDetection] = [],
        image: CGImage? = nil,
        imageSize: CGSize,
        cropRect: PixelRect,
        clusterCutThreshold: Float = defaultClusterCutThreshold
    ) -> ScreenTextGraph {
        let sampler = VisualTypographySampler(image: image, cropRect: cropRect)

        // 1. 物理切段并生成全部文本节点与视觉节点。
        var nodes: [GraphNodeID: TextGraphNode] = [:]
        var nextIDValue = 1
        var inlineRightPairs: [(from: GraphNodeID, to: GraphNodeID)] = []

        let sortedLines = ocrLines.sorted { lhs, rhs in
            let yDiff = abs(lhs.bounds.rect.midY - rhs.bounds.rect.midY)
            let tol = max(4, min(lhs.bounds.rect.height, rhs.bounds.rect.height) * 0.45)
            if yDiff <= tol {
                return lhs.bounds.rect.minX < rhs.bounds.rect.minX
            }
            return lhs.bounds.rect.minY < rhs.bounds.rect.minY
        }

        for line in sortedLines {
            let splitOutput = SegmentSplitter.split(line: line)
            var localIDs: [GraphNodeID] = []
            localIDs.reserveCapacity(splitOutput.fragments.count)

            for seg in splitOutput.fragments {
                let id = GraphNodeID(nextIDValue)
                nextIDValue += 1
                let typography = sampler?.sampleTypography(for: seg.bounds) ?? .default
                let lineHeight = max(8, seg.bounds.rect.height > 0 ? seg.bounds.rect.height : line.bounds.rect.height)
                let node = TextGraphNode(
                    id: id,
                    kind: .text(seg.fragment),
                    bounds: seg.bounds,
                    lineHeight: lineHeight,
                    typography: typography
                )
                nodes[id] = node
                localIDs.append(id)
            }

            for pair in splitOutput.inlinePairs {
                guard pair.leftIndex < localIDs.count, pair.rightIndex < localIDs.count else { continue }
                inlineRightPairs.append((from: localIDs[pair.leftIndex], to: localIDs[pair.rightIndex]))
            }
        }

        for (detIdx, visual) in visualDetections.enumerated() {
            guard !visual.region.isEmpty else { continue }
            let kind: VisualNodeKind = (visual.category == .barcode) ? .barcode : .face
            let id = GraphNodeID(nextIDValue)
            nextIDValue += 1
            let typography = sampler?.sampleTypography(for: visual.region) ?? .default
            let node = TextGraphNode(
                id: id,
                kind: .visual(kind: kind, detectionIndex: detIdx),
                bounds: visual.region,
                lineHeight: max(12, visual.region.rect.height),
                typography: typography
            )
            nodes[id] = node
        }

        guard !nodes.isEmpty else {
            return ScreenTextGraph(
                imageSize: imageSize,
                cropRect: cropRect,
                nodes: [:],
                orderedNodeIDs: [],
                outgoingEdges: [:],
                incomingEdges: [:],
                clusters: [],
                clusterByNodeID: [:],
                visualRowByNodeID: [:],
                medianLineHeight: 18
            )
        }

        let allNodes = Array(nodes.values)
        let textHeights = allNodes.compactMap { $0.isVisual ? nil : $0.lineHeight }.sorted()
        let medianLineHeight: CGFloat = textHeights.isEmpty
            ? 18
            : textHeights[textHeights.count / 2]

        // 2. 视觉行聚类（纯 Y 基线聚合）。
        let visualRowByNodeID = assignVisualRows(nodes: allNodes, medianLineHeight: medianLineHeight)

        // 3. 构建四向最近邻带权边 + 显式 `inlineRight` 边。
        var outgoing: [GraphNodeID: [SpatialEdge]] = [:]
        var incoming: [GraphNodeID: [SpatialEdge]] = [:]

        func appendEdge(_ edge: SpatialEdge) {
            // 避免重复同方向同目标边；保留权重更高者。
            if let existingIdx = outgoing[edge.from]?.firstIndex(where: { $0.to == edge.to && $0.direction == edge.direction }) {
                if edge.weight > outgoing[edge.from]![existingIdx].weight {
                    outgoing[edge.from]![existingIdx] = edge
                }
            } else {
                outgoing[edge.from, default: []].append(edge)
            }
        }

        var inlineRightLookup: Set<PairKey> = []
        for pair in inlineRightPairs {
            guard let lhs = nodes[pair.from], let rhs = nodes[pair.to] else { continue }
            inlineRightLookup.insert(PairKey(from: pair.from, to: pair.to))
            let features = SpatialEdgeFeatures(
                gapRatio: Float(max(0, rhs.bounds.rect.minX - lhs.bounds.rect.maxX) / max(8, lhs.lineHeight)),
                alignmentScore: 1.0,
                sameTypography: isSameTypography(lhs, rhs),
                mutedToPrimaryContrast: isMutedToPrimary(lhs, rhs),
                crossesBarrier: false,
                endsWithDelimiter: true
            )
            appendEdge(SpatialEdge(from: pair.from, to: pair.to, direction: .inlineRight, weight: 0.96, features: features))
            appendEdge(SpatialEdge(from: pair.to, to: pair.from, direction: .left, weight: 0.94, features: features))
        }

        // 对超大页面（> 320 节点）收紧候选窗口，确保建图耗时稳定在 15 ms 以内。
        let sortedByY = allNodes.sorted { $0.bounds.rect.minY < $1.bounds.rect.minY }
        let maxVerticalSearch = medianLineHeight * 6.5
        let maxHorizontalSearch = max(cropRect.rect.width * 0.45, medianLineHeight * 24)

        for i in sortedByY.indices {
            let u = sortedByY[i]
            var bestRight: (node: TextGraphNode, edge: SpatialEdge)?
            var bestLeft: (node: TextGraphNode, edge: SpatialEdge)?
            var bestDown: (node: TextGraphNode, edge: SpatialEdge)?
            var bestUp: (node: TextGraphNode, edge: SpatialEdge)?

            // 向下扫描（覆盖同视觉行左右邻及下方节点）。
            var j = i + 1
            while j < sortedByY.count {
                let v = sortedByY[j]
                if v.bounds.rect.minY - u.bounds.rect.maxY > maxVerticalSearch {
                    break
                }
                evaluateDirectionalCandidate(
                    from: u,
                    to: v,
                    medianLineHeight: medianLineHeight,
                    maxHorizontalSearch: maxHorizontalSearch,
                    inlineRightLookup: inlineRightLookup,
                    sampler: sampler,
                    bestRight: &bestRight,
                    bestLeft: &bestLeft,
                    bestDown: &bestDown,
                    bestUp: &bestUp
                )
                j += 1
            }

            // 向上扫描（覆盖同视觉行左右邻及上方节点）。
            var k = i - 1
            while k >= 0 {
                let v = sortedByY[k]
                if u.bounds.rect.minY - v.bounds.rect.maxY > maxVerticalSearch {
                    break
                }
                evaluateDirectionalCandidate(
                    from: u,
                    to: v,
                    medianLineHeight: medianLineHeight,
                    maxHorizontalSearch: maxHorizontalSearch,
                    inlineRightLookup: inlineRightLookup,
                    sampler: sampler,
                    bestRight: &bestRight,
                    bestLeft: &bestLeft,
                    bestDown: &bestDown,
                    bestUp: &bestUp
                )
                k -= 1
            }

            if let e = bestRight?.edge { appendEdge(e) }
            if let e = bestLeft?.edge { appendEdge(e) }
            if let e = bestDown?.edge { appendEdge(e) }
            if let e = bestUp?.edge { appendEdge(e) }
        }

        // 按紧密度降序排序出边，并构建对应的入边表。
        for nodeID in outgoing.keys {
            outgoing[nodeID]?.sort { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.to < rhs.to
            }
            for edge in outgoing[nodeID] ?? [] {
                incoming[edge.to, default: []].append(edge)
            }
        }
        for nodeID in incoming.keys {
            incoming[nodeID]?.sort { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.from < rhs.from
            }
        }

        // 4. 弱边剪枝得到独立空间分区，并按阅读顺序排序分区与节点。
        let (clusters, clusterByNodeID, orderedNodeIDs) = buildClustersAndReadingOrder(
            nodes: nodes,
            outgoingEdges: outgoing,
            visualRowByNodeID: visualRowByNodeID,
            cutThreshold: clusterCutThreshold,
            cropRect: cropRect
        )

        return ScreenTextGraph(
            imageSize: imageSize,
            cropRect: cropRect,
            nodes: nodes,
            orderedNodeIDs: orderedNodeIDs,
            outgoingEdges: outgoing,
            incomingEdges: incoming,
            clusters: clusters,
            clusterByNodeID: clusterByNodeID,
            visualRowByNodeID: visualRowByNodeID,
            medianLineHeight: medianLineHeight
        )
    }

    // MARK: - 方向候选评估与纯空间边权公式

    private struct PairKey: Hashable {
        let from: GraphNodeID
        let to: GraphNodeID
    }

    private static func evaluateDirectionalCandidate(
        from u: TextGraphNode,
        to v: TextGraphNode,
        medianLineHeight: CGFloat,
        maxHorizontalSearch: CGFloat,
        inlineRightLookup: Set<PairKey>,
        sampler: VisualTypographySampler?,
        bestRight: inout (node: TextGraphNode, edge: SpatialEdge)?,
        bestLeft: inout (node: TextGraphNode, edge: SpatialEdge)?,
        bestDown: inout (node: TextGraphNode, edge: SpatialEdge)?,
        bestUp: inout (node: TextGraphNode, edge: SpatialEdge)?
    ) {
        if inlineRightLookup.contains(PairKey(from: u.id, to: v.id))
            || inlineRightLookup.contains(PairKey(from: v.id, to: u.id))
        {
            return
        }

        let uRect = u.bounds.rect
        let vRect = v.bounds.rect
        let refH = max(8, min(u.lineHeight, v.lineHeight))

        // 计算垂直与水平重叠比例。
        let yOverlap = max(0, min(uRect.maxY, vRect.maxY) - max(uRect.minY, vRect.minY))
        let yOverlapRatio = Float(yOverlap / max(1, min(uRect.height, vRect.height)))
        let xOverlap = max(0, min(uRect.maxX, vRect.maxX) - max(uRect.minX, vRect.minX))
        let xOverlapRatio = Float(xOverlap / max(1, min(uRect.width, vRect.width)))

        // A. 左右方向（要求 Y 重叠 ≥ 0.40 或中心 Y 差 ≤ 0.55 行高，且无明显 X 倒置）。
        let sameRow = yOverlapRatio >= 0.40 || abs(uRect.midY - vRect.midY) <= refH * 0.55
        if sameRow {
            if vRect.minX >= uRect.minX - refH * 0.2, vRect.midX > uRect.midX {
                let gap = max(0, vRect.minX - uRect.maxX)
                if gap <= maxHorizontalSearch {
                    let edge = makeHorizontalEdge(
                        from: u,
                        to: v,
                        direction: .right,
                        gap: gap,
                        yOverlapRatio: max(yOverlapRatio, 0.5),
                        refH: refH,
                        medianLineHeight: medianLineHeight,
                        sampler: sampler
                    )
                    if bestRight == nil || isCloserOrTighter(edge, newGap: gap, than: bestRight!) {
                        bestRight = (v, edge)
                    }
                }
            } else if uRect.minX >= vRect.minX - refH * 0.2, vRect.midX < uRect.midX {
                let gap = max(0, uRect.minX - vRect.maxX)
                if gap <= maxHorizontalSearch {
                    let edge = makeHorizontalEdge(
                        from: u,
                        to: v,
                        direction: .left,
                        gap: gap,
                        yOverlapRatio: max(yOverlapRatio, 0.5),
                        refH: refH,
                        medianLineHeight: medianLineHeight,
                        sampler: sampler
                    )
                    if bestLeft == nil || isCloserOrTighter(edge, newGap: gap, than: bestLeft!) {
                        bestLeft = (v, edge)
                    }
                }
            }
        }

        // B. 上下方向（要求 X 有重叠，或左缘对齐差 ≤ 1.15 平均行高，且不处于同一视觉行）。
        let verticalRefH = max(8, (u.lineHeight + v.lineHeight) * 0.5)
        let leftDelta = abs(uRect.minX - vRect.minX)
        let centerDelta = abs(uRect.midX - vRect.midX)
        let alignedVertically = xOverlapRatio >= 0.25
            || leftDelta <= verticalRefH * 1.15
            || centerDelta <= verticalRefH * 1.15
        if !sameRow, alignedVertically {
            if vRect.minY >= uRect.maxY - verticalRefH * 0.25 {
                let gap = max(0, vRect.minY - uRect.maxY)
                let edge = makeVerticalEdge(
                    from: u,
                    to: v,
                    direction: .down,
                    gap: gap,
                    xOverlapRatio: xOverlapRatio,
                    leftDelta: leftDelta,
                    centerDelta: centerDelta,
                    refH: verticalRefH,
                    sampler: sampler
                )
                if bestDown == nil || isCloserOrTighter(edge, newGap: gap, than: bestDown!) {
                    bestDown = (v, edge)
                }
            } else if uRect.minY >= vRect.maxY - verticalRefH * 0.25 {
                let gap = max(0, uRect.minY - vRect.maxY)
                let edge = makeVerticalEdge(
                    from: u,
                    to: v,
                    direction: .up,
                    gap: gap,
                    xOverlapRatio: xOverlapRatio,
                    leftDelta: leftDelta,
                    centerDelta: centerDelta,
                    refH: verticalRefH,
                    sampler: sampler
                )
                if bestUp == nil || isCloserOrTighter(edge, newGap: gap, than: bestUp!) {
                    bestUp = (v, edge)
                }
            }
        }
    }

    /// 优先选择物理上更近的最近邻（避免跨越中间节点连到远处），同距离下选权重更高者。
    private static func isCloserOrTighter(
        _ candidate: SpatialEdge,
        newGap: CGFloat,
        than existing: (node: TextGraphNode, edge: SpatialEdge)
    ) -> Bool {
        let existingGap = CGFloat(existing.edge.features.gapRatio)
        let candidateGap = CGFloat(candidate.features.gapRatio)
        if abs(candidateGap - existingGap) > 0.35 {
            return candidateGap < existingGap
        }
        return candidate.weight > existing.edge.weight
    }

    private static func makeHorizontalEdge(
        from u: TextGraphNode,
        to v: TextGraphNode,
        direction: EdgeDirection,
        gap: CGFloat,
        yOverlapRatio: Float,
        refH: CGFloat,
        medianLineHeight: CGFloat,
        sampler: VisualTypographySampler?
    ) -> SpatialEdge {
        let gapRatio = Float(gap / max(8, refH))
        let sameTypo = isSameTypography(u, v)
        let mutedToPrimary = (direction == .right) && isMutedToPrimary(u, v)
        let endsDelim = (direction == .right) && (u.textFragment?.endsWithDelimiter == true)

        let diffBucket = u.typography.isSampled && v.typography.isSampled
            && u.typography.backgroundBucket != v.typography.backgroundBucket
            && abs(u.typography.backgroundLuminance - v.typography.backgroundLuminance) >= 0.08
        let hasSep = sampler?.hasSeparatorLine(between: u.bounds, and: v.bounds, horizontalAxis: true) ?? false
        let wideGutter = gap >= max(medianLineHeight * 4.2, 64)
        let crossesBarrier = diffBucket || hasSep || wideGutter

        // 水平紧密度：近距离高分，超过 2.5 倍行高平滑衰减。
        var weight: Float = exp(-gapRatio / 2.6) * (0.65 + 0.35 * min(1, yOverlapRatio))
        if endsDelim {
            weight = min(0.95, weight + 0.28)
        } else if mutedToPrimary {
            weight = min(0.92, weight + 0.16)
        } else if u.isVisual != v.isVisual, gapRatio <= 2.2 {
            // 头像与紧邻昵称/消息强关联。
            weight = min(0.90, max(weight, 0.80))
        }

        if crossesBarrier {
            weight *= 0.25
        }

        let features = SpatialEdgeFeatures(
            gapRatio: gapRatio,
            alignmentScore: min(1, yOverlapRatio),
            sameTypography: sameTypo,
            mutedToPrimaryContrast: mutedToPrimary,
            crossesBarrier: crossesBarrier,
            endsWithDelimiter: endsDelim
        )
        return SpatialEdge(from: u.id, to: v.id, direction: direction, weight: weight, features: features)
    }

    private static func makeVerticalEdge(
        from u: TextGraphNode,
        to v: TextGraphNode,
        direction: EdgeDirection,
        gap: CGFloat,
        xOverlapRatio: Float,
        leftDelta: CGFloat,
        centerDelta: CGFloat,
        refH: CGFloat,
        sampler: VisualTypographySampler?
    ) -> SpatialEdge {
        let gapRatio = Float(gap / max(8, refH))
        let leftAlignScore = max(0, 1.0 - Float(leftDelta / max(8, refH * 1.4)))
        let centerAlignScore = max(0, 1.0 - Float(centerDelta / max(8, refH * 1.4)))
        let alignment = max(xOverlapRatio, max(leftAlignScore, centerAlignScore * 0.9))

        let sameTypo = isSameTypography(u, v)
        let mutedToPrimary = (direction == .down) && isMutedToPrimary(u, v)
        let smallerAboveLarger = (direction == .down)
            && !u.isVisual
            && !v.isVisual
            && v.lineHeight >= u.lineHeight * 1.22
        let isHeaderAboveBody = mutedToPrimary || smallerAboveLarger
        let endsDelim = (direction == .down) && (u.textFragment?.endsWithDelimiter == true)

        let diffBucket = u.typography.isSampled && v.typography.isSampled
            && u.typography.backgroundBucket != v.typography.backgroundBucket
            && abs(u.typography.backgroundLuminance - v.typography.backgroundLuminance) >= 0.08
        let hasSep = sampler?.hasSeparatorLine(between: u.bounds, and: v.bounds, horizontalAxis: false) ?? false
        let wideGap = gapRatio >= 2.2
        // 聊天发言人昵称在气泡上方或浅灰标签在输入框上方时，气泡/输入框底色与画布不同属正常排版，不视为硬屏障。
        let ignoreBubbleBgContrast = isHeaderAboveBody
            && !hasSep
            && gapRatio <= 1.55
            && (leftAlignScore >= 0.40 || xOverlapRatio >= 0.35)
        let crossesBarrier = (diffBucket && !ignoreBubbleBgContrast) || hasSep || wideGap

        // 垂直紧密度：小行距 + 强左对齐给出高紧密度，用于自然串联跨行续接、聊天发言人+气泡与上下堆叠表单。
        var weight: Float = exp(-gapRatio / 1.45) * (0.45 + 0.55 * alignment)
        if direction == .down, u.textFragment?.shouldWrapToNextLine == true, gapRatio <= 0.85 {
            weight = min(0.95, weight + 0.18)
        } else if sameTypo, gapRatio <= 0.65, leftAlignScore >= 0.70 {
            weight = min(0.92, weight + 0.14)
        } else if mutedToPrimary, gapRatio <= 1.0, leftAlignScore >= 0.65 {
            // 浅灰标签在正上方、深色值在正下方（经典上下堆叠表单排版）。
            weight = min(0.92, weight + 0.18)
        } else if isHeaderAboveBody, gapRatio <= 1.55, (leftAlignScore >= 0.40 || xOverlapRatio >= 0.35) {
            // 小字号/弱对比发言人昵称紧贴下方消息气泡（气泡存在内边距导致左缘略微偏移）。
            weight = min(0.88, max(weight, 0.48) + 0.16)
        } else if endsDelim, gapRatio <= 1.0 {
            weight = min(0.90, weight + 0.16)
        }

        if crossesBarrier {
            weight *= 0.25
        }

        let features = SpatialEdgeFeatures(
            gapRatio: gapRatio,
            alignmentScore: alignment,
            sameTypography: sameTypo,
            mutedToPrimaryContrast: mutedToPrimary,
            crossesBarrier: crossesBarrier,
            endsWithDelimiter: endsDelim
        )
        return SpatialEdge(from: u.id, to: v.id, direction: direction, weight: weight, features: features)
    }

    // MARK: - 视觉行聚类与弱边剪枝分区

    private static func assignVisualRows(
        nodes: [TextGraphNode],
        medianLineHeight: CGFloat
    ) -> [GraphNodeID: Int] {
        let sorted = nodes.sorted { lhs, rhs in
            if abs(lhs.bounds.rect.midY - rhs.bounds.rect.midY) > 1 {
                return lhs.bounds.rect.midY < rhs.bounds.rect.midY
            }
            return lhs.bounds.rect.minX < rhs.bounds.rect.minX
        }

        var rowCenters: [CGFloat] = []
        var result: [GraphNodeID: Int] = [:]
        let tolerance = max(6, medianLineHeight * 0.55)

        for node in sorted {
            let midY = node.bounds.rect.midY
            if let lastCenter = rowCenters.last, abs(midY - lastCenter) <= tolerance {
                let rowIndex = rowCenters.count - 1
                result[node.id] = rowIndex
                rowCenters[rowIndex] = (lastCenter + midY) * 0.5
            } else {
                rowCenters.append(midY)
                result[node.id] = rowCenters.count - 1
            }
        }
        return result
    }

    private static func buildClustersAndReadingOrder(
        nodes: [GraphNodeID: TextGraphNode],
        outgoingEdges: [GraphNodeID: [SpatialEdge]],
        visualRowByNodeID: [GraphNodeID: Int],
        cutThreshold: Float,
        cropRect: PixelRect
    ) -> (clusters: [GraphCluster], clusterByNode: [GraphNodeID: Int], orderedNodeIDs: [GraphNodeID]) {
        // 无向邻接表：仅保留 weight >= cutThreshold 且未跨屏障的强连通边。
        var adjacency: [GraphNodeID: Set<GraphNodeID>] = [:]
        for (fromID, edges) in outgoingEdges {
            for edge in edges where edge.weight >= cutThreshold && !edge.features.crossesBarrier {
                adjacency[fromID, default: []].insert(edge.to)
                adjacency[edge.to, default: []].insert(fromID)
            }
        }

        var visited: Set<GraphNodeID> = []
        var rawComponents: [(nodeIDs: [GraphNodeID], bounds: PixelRect)] = []

        for nodeID in nodes.keys.sorted() {
            guard !visited.contains(nodeID) else { continue }
            var queue: [GraphNodeID] = [nodeID]
            visited.insert(nodeID)
            var component: [GraphNodeID] = []

            var head = 0
            while head < queue.count {
                let current = queue[head]
                head += 1
                component.append(current)
                for neighbor in adjacency[current] ?? [] where !visited.contains(neighbor) {
                    visited.insert(neighbor)
                    queue.append(neighbor)
                }
            }

            // 分区内节点按视觉行 + X 排序。
            component.sort { lhs, rhs in
                let r1 = visualRowByNodeID[lhs] ?? 0
                let r2 = visualRowByNodeID[rhs] ?? 0
                if r1 != r2 { return r1 < r2 }
                let x1 = nodes[lhs]?.bounds.rect.minX ?? 0
                let x2 = nodes[rhs]?.bounds.rect.minX ?? 0
                return x1 < x2
            }

            var unionRect = CGRect.null
            for id in component {
                if let r = nodes[id]?.bounds.rect {
                    unionRect = unionRect.isNull ? r : unionRect.union(r)
                }
            }
            rawComponents.append((component, unionRect.isNull ? PixelRect(.zero) : PixelRect(unionRect)))
        }

        // 分区阅读顺序：顶部通栏优先，其次按主纵横位置从上到下、从左到右。
        let topBarThreshold = cropRect.rect.minY + cropRect.rect.height * 0.14
        rawComponents.sort { lhs, rhs in
            let lIsHeader = lhs.bounds.rect.maxY <= topBarThreshold && lhs.bounds.rect.width >= cropRect.rect.width * 0.45
            let rIsHeader = rhs.bounds.rect.maxY <= topBarThreshold && rhs.bounds.rect.width >= cropRect.rect.width * 0.45
            if lIsHeader != rIsHeader { return lIsHeader }

            // 若两分区在 Y 上明显重叠（例如左栏 vs 右栏），则先左后右。
            let yOverlap = max(0, min(lhs.bounds.rect.maxY, rhs.bounds.rect.maxY) - max(lhs.bounds.rect.minY, rhs.bounds.rect.minY))
            let minH = max(1, min(lhs.bounds.rect.height, rhs.bounds.rect.height))
            if yOverlap / minH >= 0.40 {
                return lhs.bounds.rect.minX < rhs.bounds.rect.minX
            }
            return lhs.bounds.rect.minY < rhs.bounds.rect.minY
        }

        var clusters: [GraphCluster] = []
        var clusterByNode: [GraphNodeID: Int] = [:]
        var orderedNodeIDs: [GraphNodeID] = []
        orderedNodeIDs.reserveCapacity(nodes.count)

        for (index, item) in rawComponents.enumerated() {
            let clusterID = index + 1
            clusters.append(GraphCluster(id: clusterID, nodeIDs: item.nodeIDs, bounds: item.bounds))
            for id in item.nodeIDs {
                clusterByNode[id] = clusterID
                orderedNodeIDs.append(id)
            }
        }

        return (clusters, clusterByNode, orderedNodeIDs)
    }

    private static func isSameTypography(_ u: TextGraphNode, _ v: TextGraphNode) -> Bool {
        guard !u.isVisual, !v.isVisual else { return false }
        let ratio = max(u.lineHeight, v.lineHeight) / max(1, min(u.lineHeight, v.lineHeight))
        guard ratio <= 1.22 else { return false }
        if u.typography.isSampled, v.typography.isSampled {
            return abs(u.typography.contrast - v.typography.contrast) <= 0.18
        }
        return true
    }

    private static func isMutedToPrimary(_ u: TextGraphNode, _ v: TextGraphNode) -> Bool {
        guard !u.isVisual, !v.isVisual else { return false }
        guard u.typography.isSampled, v.typography.isSampled else { return false }
        return (v.typography.contrast - u.typography.contrast) >= 0.14
    }
}
