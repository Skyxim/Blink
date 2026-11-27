import CoreGraphics
import Foundation
import MosaCore
import Testing
@testable import MosaCanvas

@Suite("CaptureDocument 编辑与撤销测试")
@MainActor
struct CaptureDocumentTests {
    private func makeDummyFrame() -> CapturedFrame {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: 100,
            height: 80,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = context.makeImage()!
        let geometry = DisplayGeometry(
            displayID: 1,
            globalFrame: GlobalScreenRect(x: 0, y: 0, width: 50, height: 40),
            primaryDisplayHeight: 40,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(displayID: 1, image: image, geometry: geometry, windows: [])
    }

    @Test("添加与切换打码支持撤销和重做")
    func redactionEditUndoRedo() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        let item = RedactionItem(
            regions: [PixelRect(x: 10, y: 10, width: 30, height: 12)],
            style: .solidBlock
        )

        doc.apply(.addRedaction(item))
        #expect(doc.redactions.count == 1)
        #expect(doc.redactions[0].isEnabled)

        doc.apply(.setRedactionEnabled(item.id, false))
        #expect(doc.redactions[0].isEnabled == false)

        doc.undoManager.undo()
        #expect(doc.redactions.count == 1)
        #expect(doc.redactions[0].isEnabled)

        doc.undoManager.undo()
        #expect(doc.redactions.isEmpty)

        doc.undoManager.redo()
        #expect(doc.redactions.count == 1)
        #expect(doc.redactions[0].isEnabled)

        doc.undoManager.redo()
        #expect(doc.redactions[0].isEnabled == false)
    }
}
