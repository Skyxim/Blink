import Foundation
import MosaCore
import Observation

/// 矢量标注占位模型（Phase 1 扩展完整图形与样式）。
public enum Annotation: Sendable, Identifiable, Hashable {
    case rect(id: UUID, bounds: PixelRect)

    public var id: UUID {
        switch self {
        case let .rect(id, _):
            return id
        }
    }
}

/// 画布中的单条打码项（手动打码或检测建议）。
public struct RedactionItem: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let suggestionID: SuggestionID?
    public var regions: [PixelRect]
    public var style: RedactionStyle
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        suggestionID: SuggestionID? = nil,
        regions: [PixelRect],
        style: RedactionStyle,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.suggestionID = suggestionID
        self.regions = regions
        self.style = style
        self.isEnabled = isEnabled
    }
}

/// 文档唯一写操作命令，所有修改统一登记撤销。
public enum DocumentEdit: Sendable {
    case setCropRect(PixelRect)
    case addAnnotation(Annotation)
    case removeAnnotation(UUID)
    case addRedaction(RedactionItem)
    case removeRedaction(UUID)
    case setRedactionEnabled(UUID, Bool)
}

/// 单次截图会话产生的共享文档，由悬浮工具栏、贴图窗口与辅助窗口共同持有。
@Observable
public final class CaptureDocument {
    public let id: UUID
    public let frame: CapturedFrame
    public private(set) var cropRect: PixelRect
    public private(set) var annotations: [Annotation] = []
    public private(set) var redactions: [RedactionItem] = []

    @ObservationIgnored
    public let undoManager = UndoManager()

    public init(id: UUID = UUID(), frame: CapturedFrame, cropRect: PixelRect? = nil) {
        self.id = id
        self.frame = frame
        self.cropRect = cropRect ?? frame.fullPixelRect
        self.undoManager.groupsByEvent = false
    }

    public func apply(_ edit: DocumentEdit) {
        let shouldManageGrouping = !undoManager.isUndoing && !undoManager.isRedoing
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
            let previous = cropRect
            cropRect = newRect
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.setCropRect(previous))
            }

        case let .addAnnotation(annotation):
            annotations.append(annotation)
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.removeAnnotation(annotation.id))
            }

        case let .removeAnnotation(id):
            guard let index = annotations.firstIndex(where: { $0.id == id }) else { return }
            let removed = annotations.remove(at: index)
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.addAnnotation(removed))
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
                doc.apply(.addRedaction(removed))
            }

        case let .setRedactionEnabled(id, enabled):
            guard let index = redactions.firstIndex(where: { $0.id == id }) else { return }
            let previous = redactions[index].isEnabled
            redactions[index].isEnabled = enabled
            undoManager.registerUndo(withTarget: self) { doc in
                doc.apply(.setRedactionEnabled(id, previous))
            }
        }
    }
}
