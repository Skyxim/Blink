import Foundation
import BlinkCore
import Observation

/// OCR 识别出的只读文本行，坐标与截图像素一致。
public nonisolated struct OCRTextOverlayLine: Sendable, Identifiable, Hashable {
    public let id: Int
    public let text: String
    public let pixelRect: PixelRect

    public init(id: Int, text: String, pixelRect: PixelRect) {
        self.id = id
        self.text = text
        self.pixelRect = pixelRect
    }
}

/// 画布中的单条打码项（手动绘制或自动检测建议）。
public nonisolated struct RedactionItem: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let suggestionID: SuggestionID?
    public var regions: [PixelRect]
    public var style: RedactionStyle
    public var isEnabled: Bool
    public var category: SensitiveCategory?
    public var source: DetectionSource?
    public var reason: String?

    public init(
        id: UUID = UUID(),
        suggestionID: SuggestionID? = nil,
        regions: [PixelRect],
        style: RedactionStyle,
        isEnabled: Bool = true,
        category: SensitiveCategory? = nil,
        source: DetectionSource? = nil,
        reason: String? = nil
    ) {
        self.id = id
        self.suggestionID = suggestionID
        self.regions = regions
        self.style = style
        self.isEnabled = isEnabled
        self.category = category
        self.source = source
        self.reason = reason
    }

    /// 从检测建议构造画布打码项。
    public init(suggestion: RedactionSuggestion, id: UUID = UUID()) {
        self.id = id
        self.suggestionID = suggestion.id
        self.regions = suggestion.regions
        self.style = suggestion.style
        self.isEnabled = suggestion.isEnabled
        self.category = suggestion.category
        self.source = suggestion.source
        self.reason = suggestion.reason
    }

    /// 是否为用户手动绘制的打码项。
    public var isManual: Bool {
        suggestionID == nil
    }
}

/// 文档唯一写操作命令，所有修改统一登记撤销。
public nonisolated enum DocumentEdit: Sendable {
    case setCropRect(PixelRect)
    case addAnnotation(Annotation)
    case updateAnnotation(Annotation)
    case removeAnnotation(UUID)
    case addRedaction(RedactionItem)
    case removeRedaction(UUID)
    case setRedactionEnabled(UUID, Bool)
    case setRedactionStyle(UUID, RedactionStyle)
    case replaceSuggestions([RedactionSuggestion])
}

/// 单次截图会话产生的共享文档，由悬浮工具栏、贴图窗口与辅助窗口共同持有。
@MainActor
@Observable
public final class CaptureDocument {
    public let id: UUID
    public let frame: CapturedFrame
    public private(set) var cropRect: PixelRect
    public private(set) var annotations: [Annotation] = []
    public private(set) var redactions: [RedactionItem] = []
    public private(set) var ocrTextLines: [OCRTextOverlayLine] = []

    /// 当前悬停高亮的打码建议标识（不记入撤销栈，供辅助窗口侧栏与画布联动）。
    public var highlightedSuggestionID: SuggestionID?

    @ObservationIgnored
    public let undoManager = UndoManager()

    /// 嵌套批量编辑分组深度，保证 `performGroupedEdits` 合并为单步撤销。
    @ObservationIgnored
    private var editGroupDepth: Int = 0

    /// 记录用户手动调整过的建议开关状态，按 `SuggestionID` 跨重跑稳定保留。
    @ObservationIgnored
    private var manualSuggestionEnabledOverrides: [SuggestionID: Bool] = [:]

    public init(id: UUID = UUID(), frame: CapturedFrame, cropRect: PixelRect? = nil) {
        self.id = id
        self.frame = frame
        self.cropRect = cropRect ?? frame.fullPixelRect
        self.undoManager.groupsByEvent = false
    }

    /// 将多个连续编辑合并为撤销栈中的单步原子操作。
    public func performGroupedEdits(_ body: () -> Void) {
        let shouldManageGrouping = !undoManager.isUndoing && !undoManager.isRedoing && editGroupDepth == 0
        if shouldManageGrouping {
            undoManager.beginUndoGrouping()
        }
        editGroupDepth += 1
        defer {
            editGroupDepth -= 1
            if shouldManageGrouping {
                undoManager.endUndoGrouping()
            }
        }
        body()
    }

    /// 计算下一个自动递增序号（基于当前画布中已有序号最大值 + 1，天然兼容撤销与删除）。
    public func nextCounterNumber() -> Int {
        var maxNumber = 0
        for annotation in annotations {
            if case let .counter(_, _, number, _) = annotation {
                maxNumber = max(maxNumber, number)
            }
        }
        return maxNumber + 1
    }

    /// 根据 `SuggestionID` 查找对应的打码项。
    public func redaction(for suggestionID: SuggestionID) -> RedactionItem? {
        redactions.first { $0.suggestionID == suggestionID }
    }

    /// 当前处于启用状态的打码项列表。
    public var activeRedactions: [RedactionItem] {
        redactions.filter(\.isEnabled)
    }

    /// 设置当前选区的 OCR 文本叠加层；OCR 结果不参与撤销栈。
    public func setOCRTextLines(_ lines: [OCRTextOverlayLine]) {
        ocrTextLines = lines
    }

    /// 唯一文档写入入口，所有修改自动登记到 `undoManager`。
    public func apply(_ edit: DocumentEdit) {
        let shouldManageGrouping = !undoManager.isUndoing && !undoManager.isRedoing && editGroupDepth == 0
        if shouldManageGrouping {
            undoManager.beginUndoGrouping()
        }
        defer {
            if shouldManageGrouping {
                undoManager.endUndoGrouping()
            }
        }

        switch edit {
        case let .setCropRect(newRect):
            let clamped = newRect.clamped(to: frame.fullPixelRect.rect.size)
            guard clamped != cropRect else { return }
            let previous = cropRect
            cropRect = clamped
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.setCropRect(previous))
            }

        case let .addAnnotation(annotation):
            annotations.append(annotation)
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.removeAnnotation(annotation.id))
            }

        case let .updateAnnotation(updated):
            guard let index = annotations.firstIndex(where: { $0.id == updated.id }) else { return }
            let previous = annotations[index]
            guard previous != updated else { return }
            annotations[index] = updated
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.updateAnnotation(previous))
            }

        case let .removeAnnotation(id):
            guard let index = annotations.firstIndex(where: { $0.id == id }) else { return }
            let removed = annotations.remove(at: index)
            undoManager.registerUndo(withTarget: self) { doc in
                doc.insertAnnotation(removed, at: index)
            }

        case let .addRedaction(item):
            redactions.append(item)
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.removeRedaction(item.id))
            }

        case let .removeRedaction(id):
            guard let index = redactions.firstIndex(where: { $0.id == id }) else { return }
            let removed = redactions.remove(at: index)
            undoManager.registerUndo(withTarget: self) { doc in
                doc.insertRedaction(removed, at: index)
            }

        case let .setRedactionEnabled(id, enabled):
            guard let index = redactions.firstIndex(where: { $0.id == id }) else { return }
            let previous = redactions[index].isEnabled
            guard previous != enabled else { return }
            redactions[index].isEnabled = enabled
            if let suggestionID = redactions[index].suggestionID {
                manualSuggestionEnabledOverrides[suggestionID] = enabled
            }
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.setRedactionEnabled(id, previous))
            }

        case let .setRedactionStyle(id, style):
            guard let index = redactions.firstIndex(where: { $0.id == id }) else { return }
            let previous = redactions[index].style
            guard previous != style else { return }
            redactions[index].style = style
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.setRedactionStyle(id, previous))
            }

        case let .replaceSuggestions(suggestions):
            let previousSuggestions = redactions.filter { !$0.isManual }
            let existingBySuggestionID: [SuggestionID: RedactionItem] = Dictionary(
                uniqueKeysWithValues: previousSuggestions.compactMap { item in
                    guard let sid = item.suggestionID else { return nil }
                    return (sid, item)
                }
            )

            let updatedSuggestionItems: [RedactionItem] = suggestions.map { suggestion in
                let existing = existingBySuggestionID[suggestion.id]
                let resolvedEnabled = manualSuggestionEnabledOverrides[suggestion.id]
                    ?? existing?.isEnabled
                    ?? suggestion.isEnabled
                return RedactionItem(
                    id: existing?.id ?? UUID(),
                    suggestionID: suggestion.id,
                    regions: suggestion.regions,
                    style: existing?.style ?? suggestion.style,
                    isEnabled: resolvedEnabled,
                    category: suggestion.category,
                    source: suggestion.source,
                    reason: suggestion.reason
                )
            }

            guard previousSuggestions != updatedSuggestionItems else { return }
            replaceSuggestionItems(with: updatedSuggestionItems, previousSuggestions: previousSuggestions)
        }
    }

    // MARK: - 内部撤销辅助

    private func insertAnnotation(_ annotation: Annotation, at index: Int) {
        let clampedIndex = min(max(index, 0), annotations.count)
        annotations.insert(annotation, at: clampedIndex)
        undoManager.registerUndo(withTarget: self) { doc in
            doc.apply(.removeAnnotation(annotation.id))
        }
    }

    private func insertRedaction(_ item: RedactionItem, at index: Int) {
        let clampedIndex = min(max(index, 0), redactions.count)
        redactions.insert(item, at: clampedIndex)
        undoManager.registerUndo(withTarget: self) { doc in
            doc.apply(.removeRedaction(item.id))
        }
    }

    /// 仅替换建议打码项，完整保留所有用户手动绘制的打码项（`suggestionID == nil`）。
    private func replaceSuggestionItems(
        with newSuggestions: [RedactionItem],
        previousSuggestions: [RedactionItem]
    ) {
        let manualItems = redactions.filter(\.isManual)
        redactions = manualItems + newSuggestions
        undoManager.registerUndo(withTarget: self) { doc in
            doc.replaceSuggestionItems(with: previousSuggestions, previousSuggestions: newSuggestions)
        }
    }
}
