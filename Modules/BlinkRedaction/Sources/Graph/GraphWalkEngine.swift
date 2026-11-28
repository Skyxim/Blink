import CoreGraphics
import Foundation
import BlinkCore

/// 通用空间关系图遍历引擎（零内容分析）：
/// 提供「全局最紧边优先抢占递归」「跨行续接拼接」「同列延伸」与「反向最紧回溯」，
/// 通过可插拔的停止谓词让规则层与 AI 投影层按需消费同一张 `ScreenTextGraph`。
public enum GraphWalkEngine {
    /// 一对主从紧邻绑定（例如前置节点 → 后置/下方节点）。
    public struct PrimaryBinding: Sendable, Hashable {
        public let sourceID: GraphNodeID
        public let targetID: GraphNodeID
        public let direction: EdgeDirection
        public let weight: Float

        public init(sourceID: GraphNodeID, targetID: GraphNodeID, direction: EdgeDirection, weight: Float) {
            self.sourceID = sourceID
            self.targetID = targetID
            self.direction = direction
            self.weight = weight
        }
    }

    /// 反向回溯结果：沿最紧入边找到的前置或上方关联节点。
    public struct ReverseNeighbor: Sendable, Hashable {
        public let nodeID: GraphNodeID
        public let edgeDirection: EdgeDirection
        public let weight: Float
        public let hops: Int

        public init(nodeID: GraphNodeID, edgeDirection: EdgeDirection, weight: Float, hops: Int) {
            self.nodeID = nodeID
            self.edgeDirection = edgeDirection
            self.weight = weight
            self.hops = hops
        }
    }

    // MARK: - 1. 全局最紧边优先配对（Priority-First Claim）

    /// 从候选源节点集合出发，按全局边权从紧到松抢占主从绑定（仅沿 `inlineRight` / `right` / `down`）。
    /// - Parameters:
    ///   - graph: 纯文本空间关系图。
    ///   - sourceIDs: 允许作为主端起点的节点集合（由上层决定，如高分标签节点）。
    ///   - isBlockedTarget: 目标屏障谓词（例如目标本身也是标签时返回 `true`，阻止串联标签）。
    ///   - minWeight: 允许建立绑定的最低紧密度阈值（默认 `0.50`）。
    ///   - ambiguityMargin: 当某起点的 `right` 与 `down` 权重差小于此值且均低于 `0.72` 时放弃强绑定，留给 AI 判断。
    public static func resolveTightestBindings(
        in graph: ScreenTextGraph,
        sourceIDs: Set<GraphNodeID>,
        isBlockedTarget: (GraphNodeID) -> Bool,
        minWeight: Float = 0.50,
        ambiguityMargin: Float = 0.12
    ) -> [PrimaryBinding] {
        guard !sourceIDs.isEmpty else { return [] }

        let allowedDirections: Set<EdgeDirection> = [.inlineRight, .right, .down]
        var candidateEdges: [SpatialEdge] = []

        for sourceID in sourceIDs {
            guard let edges = graph.outgoingEdges[sourceID] else { continue }
            let valid = edges.filter { edge in
                allowedDirections.contains(edge.direction)
                    && !edge.features.crossesBarrier
                    && edge.weight >= minWeight
                    && !isBlockedTarget(edge.to)
            }
            guard !valid.isEmpty else { continue }

            // 显式 `inlineRight` 无歧义，直接入队。
            if let inlineEdge = valid.first(where: { $0.direction == .inlineRight }) {
                candidateEdges.append(inlineEdge)
                continue
            }

            // 歧义守卫：right 与 down 权重非常接近且都未达到强绑定阈值时，不强行锁死。
            let bestRight = valid.first(where: { $0.direction == .right })
            let bestDown = valid.first(where: { $0.direction == .down })
            if let r = bestRight, let d = bestDown {
                let highest = max(r.weight, d.weight)
                if highest < 0.72, abs(r.weight - d.weight) < ambiguityMargin {
                    continue
                }
            }

            candidateEdges.append(contentsOf: valid)
        }

        // 全局按边权降序抢占，确保最紧密的关系先锁定，天然防冲突与成环。
        candidateEdges.sort { lhs, rhs in
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            if lhs.direction == .inlineRight, rhs.direction != .inlineRight { return true }
            if rhs.direction == .inlineRight, lhs.direction != .inlineRight { return false }
            return lhs.from < rhs.from
        }

        var claimedSources: Set<GraphNodeID> = []
        var claimedTargets: Set<GraphNodeID> = []
        var bindings: [PrimaryBinding] = []

        for edge in candidateEdges {
            guard !claimedSources.contains(edge.from),
                  !claimedTargets.contains(edge.to)
            else {
                continue
            }
            claimedSources.insert(edge.from)
            claimedTargets.insert(edge.to)
            bindings.append(
                PrimaryBinding(
                    sourceID: edge.from,
                    targetID: edge.to,
                    direction: edge.direction,
                    weight: edge.weight
                )
            )
        }

        return bindings
    }

    // MARK: - 2. 跨行续接深度递归缝合（StitchedTextSpan）

    /// 从起点节点出发，沿最紧的 `down` 续行边深度递归串联折行文本，生成带精确 `sourceMap` 的 `StitchedTextSpan`。
    public static func stitchContinuation(
        from startID: GraphNodeID,
        in graph: ScreenTextGraph,
        minWeight: Float = 0.68,
        maxNodes: Int = 8,
        shouldStopBefore: (GraphNodeID, SpatialEdge) -> Bool = { _, _ in false }
    ) -> StitchedTextSpan? {
        guard let startNode = graph.nodes[startID], let startText = startNode.text else {
            return nil
        }

        var chainIDs: [GraphNodeID] = [startID]
        var visited: Set<GraphNodeID> = [startID]
        var currentID = startID

        while chainIDs.count < maxNodes {
            guard let downEdge = graph.tightestEdge(from: currentID, direction: .down),
                  !visited.contains(downEdge.to),
                  !downEdge.features.crossesBarrier,
                  downEdge.weight >= minWeight,
                  downEdge.features.sameTypography,
                  downEdge.features.gapRatio <= 0.85,
                  downEdge.features.alignmentScore >= 0.60,
                  let currentNode = graph.nodes[currentID],
                  let nextNode = graph.nodes[downEdge.to],
                  !nextNode.isVisual,
                  !shouldStopBefore(downEdge.to, downEdge)
            else {
                break
            }

            // 真正的折行续接必须与当前段左缘对齐（或由 Vision 显式标记 shouldWrapToNextLine），
            // 防止缩进的 KV 值（如 x=95）错误吞并下方顶格新段落（x=40）。
            let leftEdgeDelta = abs(nextNode.bounds.rect.minX - currentNode.bounds.rect.minX)
            let leftAlignTolerance = max(16, currentNode.lineHeight * 1.15)
            let explicitlyWrapped = currentNode.textFragment?.shouldWrapToNextLine == true
            if !explicitlyWrapped, leftEdgeDelta > leftAlignTolerance {
                break
            }

            // 确认下一行没有更紧的左邻/内联前驱（若有，则下一行属于另一个独立字段，不能并入当前续行）。
            if let nextLeft = graph.tightestIncomingEdge(to: downEdge.to, directions: [.inlineRight, .right]),
               nextLeft.weight >= downEdge.weight * 0.92,
               !nextLeft.features.crossesBarrier
            {
                break
            }

            visited.insert(downEdge.to)
            chainIDs.append(downEdge.to)
            currentID = downEdge.to
        }

        return buildStitchedSpan(nodeIDs: chainIDs, startTextFallback: startText, in: graph)
    }

    /// 将一组有序文本节点拼接为 `StitchedTextSpan`，根据中英文边界自动补空格并记录精确 `sourceMap`。
    public static func buildStitchedSpan(
        nodeIDs: [GraphNodeID],
        startTextFallback: String? = nil,
        in graph: ScreenTextGraph
    ) -> StitchedTextSpan? {
        guard !nodeIDs.isEmpty else { return nil }
        if nodeIDs.count == 1, let onlyID = nodeIDs.first {
            let text = graph.nodes[onlyID]?.text ?? startTextFallback ?? ""
            guard !text.isEmpty else { return nil }
            let fullRange = text.startIndex ..< text.endIndex
            return StitchedTextSpan(
                nodeIDs: [onlyID],
                logicalText: text,
                sourceMap: [StitchedSourceSegment(logicalRange: fullRange, nodeID: onlyID)]
            )
        }

        var combined = ""
        var rawRanges: [(utf16Start: Int, utf16End: Int, nodeID: GraphNodeID)] = []

        for nodeID in nodeIDs {
            guard let text = graph.nodes[nodeID]?.text, !text.isEmpty else { continue }
            if !combined.isEmpty, needsSpaceJoin(between: combined, and: text) {
                combined.append(" ")
            }
            let startUTF16 = combined.utf16.count
            combined.append(text)
            let endUTF16 = combined.utf16.count
            rawRanges.append((startUTF16, endUTF16, nodeID))
        }

        guard !combined.isEmpty else { return nil }
        let sourceMap: [StitchedSourceSegment] = rawRanges.compactMap { item in
            guard let lower = combined.utf16.index(combined.startIndex, offsetBy: item.utf16Start, limitedBy: combined.endIndex),
                  let upper = combined.utf16.index(combined.startIndex, offsetBy: item.utf16End, limitedBy: combined.endIndex),
                  lower < upper
            else {
                return nil
            }
            return StitchedSourceSegment(logicalRange: lower ..< upper, nodeID: item.nodeID)
        }
        return StitchedTextSpan(nodeIDs: nodeIDs, logicalText: combined, sourceMap: sourceMap)
    }

    // MARK: - 3. 同列向下深度递归延伸

    /// 从表头或列首节点沿同列最紧 `down` 边递归延伸，收集列内数据节点。
    public static func walkColumn(
        from headerID: GraphNodeID,
        in graph: ScreenTextGraph,
        minWeight: Float = 0.42,
        maxDepth: Int = 40,
        shouldStopBefore: (GraphNodeID, SpatialEdge) -> Bool
    ) -> [GraphNodeID] {
        var collected: [GraphNodeID] = []
        var visited: Set<GraphNodeID> = [headerID]
        var currentID = headerID

        while collected.count < maxDepth {
            guard let downEdge = graph.tightestEdge(from: currentID, direction: .down),
                  !visited.contains(downEdge.to),
                  !downEdge.features.crossesBarrier,
                  downEdge.weight >= minWeight,
                  downEdge.features.alignmentScore >= 0.45,
                  !shouldStopBefore(downEdge.to, downEdge)
            else {
                break
            }

            visited.insert(downEdge.to)
            collected.append(downEdge.to)
            currentID = downEdge.to
        }

        return collected
    }

    // MARK: - 4. 反向最紧回溯（查治理前置/上方节点）

    /// 从目标节点出发，沿最紧入边（`inlineRight` / `right` / `down`）反向递归 1~maxDepth 跳，
    /// 返回按紧密度排序的潜在治理节点列表（供上层读取左邻/上邻语境）。
    public static func walkReverse(
        from nodeID: GraphNodeID,
        in graph: ScreenTextGraph,
        maxDepth: Int = 2,
        minWeight: Float = 0.45,
        shouldStopAt: (GraphNodeID) -> Bool = { _ in false }
    ) -> [ReverseNeighbor] {
        guard maxDepth >= 1 else { return [] }
        let reverseDirections: Set<EdgeDirection> = [.inlineRight, .right, .down]

        var visited: Set<GraphNodeID> = [nodeID]
        var results: [ReverseNeighbor] = []

        func dfs(current: GraphNodeID, depth: Int, pathWeight: Float) {
            guard depth <= maxDepth else { return }
            guard let incoming = graph.incomingEdges[current] else { return }

            for edge in incoming where reverseDirections.contains(edge.direction) {
                guard !edge.features.crossesBarrier,
                      edge.weight >= minWeight,
                      !visited.contains(edge.from)
                else {
                    continue
                }
                let combinedWeight = pathWeight * edge.weight
                visited.insert(edge.from)
                results.append(
                    ReverseNeighbor(
                        nodeID: edge.from,
                        edgeDirection: edge.direction,
                        weight: combinedWeight,
                        hops: depth
                    )
                )
                if !shouldStopAt(edge.from) {
                    dfs(current: edge.from, depth: depth + 1, pathWeight: combinedWeight)
                }
            }
        }

        dfs(current: nodeID, depth: 1, pathWeight: 1.0)
        return results.sorted { lhs, rhs in
            if lhs.hops != rhs.hops { return lhs.hops < rhs.hops }
            return lhs.weight > rhs.weight
        }
    }

    // MARK: - 5. 邻域查询（供 L4 漂移修复与视觉-文本联动）

    /// 返回指定节点在图上 `maxHops` 跳内的邻居节点 ID（按边权与跳数排序）。
    public static func neighbors(
        of nodeID: GraphNodeID,
        in graph: ScreenTextGraph,
        maxHops: Int = 1,
        minWeight: Float = 0.25
    ) -> [GraphNodeID] {
        guard maxHops >= 1 else { return [] }
        var visited: Set<GraphNodeID> = [nodeID]
        var frontier: [GraphNodeID] = [nodeID]
        var result: [GraphNodeID] = []

        for _ in 0 ..< maxHops {
            var nextFrontier: [GraphNodeID] = []
            for current in frontier {
                let edges = (graph.outgoingEdges[current] ?? []) + (graph.incomingEdges[current] ?? [])
                let sorted = edges.sorted { $0.weight > $1.weight }
                for edge in sorted where edge.weight >= minWeight {
                    let other = edge.from == current ? edge.to : edge.from
                    if visited.insert(other).inserted {
                        result.append(other)
                        nextFrontier.append(other)
                    }
                }
            }
            frontier = nextFrontier
            if frontier.isEmpty { break }
        }
        return result
    }

    // MARK: - 中英文拼接空白判断

    private static func needsSpaceJoin(between lhs: String, and rhs: String) -> Bool {
        guard let lastScalar = lhs.unicodeScalars.last,
              let firstScalar = rhs.unicodeScalars.first
        else {
            return false
        }
        // 中日韩汉字之间直接无缝拼接（避免把跨行中文地址拆出多余空格）；英文/数字单词之间补单空格。
        let lhsIsCJK = isCJK(lastScalar)
        let rhsIsCJK = isCJK(firstScalar)
        if lhsIsCJK && rhsIsCJK {
            return false
        }
        if lastScalar == "-" || lastScalar == "/" || lastScalar == "_" || lastScalar == "." {
            return false
        }
        return true
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00 ... 0x9FFF).contains(scalar.value)
            || (0x3400 ... 0x4DBF).contains(scalar.value)
            || (0xF900 ... 0xFAFF).contains(scalar.value)
    }
}
