import Foundation
import BlinkCore

/// AI 输入完整性诊断结果。
public struct AIInputCompletenessReport: Sendable, Equatable {
    /// OCR 已识别但未进入 AI 投影的文本行。
    public let omittedLineIndices: [Int]
    /// 结构投影覆盖率 `[0, 1]`；按实际渲染或本机安全遮罩覆盖的 OCR 行比例计算。
    public let coverageRatio: Float
    /// 是否包含难以通过视觉行聚类稳定表达的复杂版面。
    public let containsComplexLayout: Bool

    public init(
        omittedLineIndices: [Int],
        coverageRatio: Float,
        containsComplexLayout: Bool
    ) {
        self.omittedLineIndices = omittedLineIndices
        self.coverageRatio = coverageRatio
        self.containsComplexLayout = containsComplexLayout
    }

    public var isComplete: Bool {
        omittedLineIndices.isEmpty && coverageRatio >= 0.98
    }
}

/// AI 输入完整性校验器。
///
/// 空间关系投影为了可读性会忽略部分节点；但打码属于召回优先任务，任何 OCR 文本都不能在 AI 判断前消失。
/// 这里不尝试猜测遗漏节点的语义，只生成一张确定性的原始阅读顺序底稿，作为模型输入的后备事实源。
public enum AIInputCompletenessValidator {
    public static let rawFallbackSectionTitle = "## 遗漏 OCR 行（按阅读顺序）"
    /// 原始 OCR 后备行保留编号起点，避免与 `[#n]` 槽位号发生语义冲突。
    public static let rawLineIDBase = 100_000

    public static func report(
        projection: AIProjection,
        ocrLines: [OCRLine],
        graph: ScreenTextGraph
    ) -> AIInputCompletenessReport {
        let expectedLineIndices = Set(ocrLines.map(\.index))
        let omitted = expectedLineIndices.subtracting(projection.representedLineIndices).sorted()
        let coverage = expectedLineIndices.isEmpty
            ? 1
            : Float(projection.representedLineIndices.intersection(expectedLineIndices).count) / Float(expectedLineIndices.count)

        let rowCounts = Dictionary(grouping: graph.visualRowByNodeID.values, by: { $0 })
            .mapValues(\.count)
        let maxNodesInRow = rowCounts.values.max() ?? 0
        let complex = maxNodesInRow >= 6 || graph.clusters.count >= 5

        return AIInputCompletenessReport(
            omittedLineIndices: omitted,
            coverageRatio: coverage,
            containsComplexLayout: complex
        )
    }

    /// 构建遗漏 OCR 行底稿；同一行不拆分、不猜测字段关系，确保模型始终能看到完整文本。
    public static func rawLinesText(ocrLines: [OCRLine]) -> String {
        numberedLinesText(ocrLines: ocrLines)
    }

    /// 仅输出指定 OCR 行的原始文本，并采用 `[#100000+n]` 保留编号。
    public static func rawLinesText(lineIndices: [Int], ocrLines: [OCRLine]) -> String {
        let requested = Set(lineIndices)
        return numberedLinesText(ocrLines: ocrLines.filter { requested.contains($0.index) })
    }

    public static func rawLineID(for lineIndex: Int) -> Int {
        rawLineIDBase + lineIndex
    }

    public static func lineIndex(forRawLineID id: Int) -> Int? {
        guard id >= rawLineIDBase else { return nil }
        return id - rawLineIDBase
    }

    static func numberedLinesText(ocrLines: [OCRLine]) -> String {
        let sorted = ocrLines.sorted { lhs, rhs in
            let yDelta = abs(lhs.bounds.rect.midY - rhs.bounds.rect.midY)
            let tolerance = max(4, min(lhs.bounds.rect.height, rhs.bounds.rect.height) * 0.45)
            if yDelta > tolerance {
                return lhs.bounds.rect.midY < rhs.bounds.rect.midY
            }
            return lhs.bounds.rect.minX < rhs.bounds.rect.minX
        }
        return sorted
            .map { "[#\(rawLineID(for: $0.index))] \($0.text)" }
            .joined(separator: "\n")
    }
}
