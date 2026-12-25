import CoreGraphics
import Foundation
import BlinkCore
import Testing
@testable import BlinkCanvas

@Suite("CaptureDocument 与标注模型测试", .timeLimit(.minutes(1)))
@MainActor
struct CaptureDocumentTests {
    private func makeDummyFrame(width: Int = 200, height: Int = 160) -> CapturedFrame {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = context.makeImage()!
        let geometry = DisplayGeometry(
            displayID: 1,
            globalFrame: GlobalScreenRect(
                x: 0,
                y: 0,
                width: CGFloat(width) / 2.0,
                height: CGFloat(height) / 2.0
            ),
            primaryDisplayHeight: CGFloat(height) / 2.0,
            backingScaleFactor: 2.0
        )
        return CapturedFrame(displayID: 1, image: image, geometry: geometry, windows: [])
    }

    @Test("OCR 文字选择模式与标注工具互斥")
    func ocrSelectionMode() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        let canvas = CanvasView(document: doc)
        #expect(!canvas.isSelectingOCRText)
        canvas.isOCRSelectionEnabled = true
        #expect(canvas.isSelectingOCRText)
        canvas.activeTool = .rect
        #expect(!canvas.isSelectingOCRText)
        canvas.activeTool = .select
        #expect(canvas.isSelectingOCRText)
        canvas.isOCRSelectionEnabled = false
        #expect(!canvas.isSelectingOCRText)
    }

    @Test("添加、切换样式与开关打码支持原子撤销和重做")
    func redactionEditUndoRedo() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        let item = RedactionItem(
            regions: [PixelRect(x: 10, y: 10, width: 30, height: 12)],
            style: .solidBlock
        )

        doc.apply(.addRedaction(item))
        #expect(doc.redactions.count == 1)
        #expect(doc.redactions[0].isEnabled)
        #expect(doc.redactions[0].style == .solidBlock)

        doc.apply(.setRedactionEnabled(item.id, false))
        #expect(doc.redactions[0].isEnabled == false)

        doc.apply(.setRedactionStyle(item.id, .pixelate))
        #expect(doc.redactions[0].style == .pixelate)

        doc.undoManager.undo()
        #expect(doc.redactions[0].style == .solidBlock)

        doc.undoManager.undo()
        #expect(doc.redactions[0].isEnabled)

        doc.undoManager.undo()
        #expect(doc.redactions.isEmpty)

        doc.undoManager.redo()
        #expect(doc.redactions.count == 1)
        #expect(doc.redactions[0].isEnabled)

        doc.undoManager.redo()
        #expect(doc.redactions[0].isEnabled == false)

        doc.undoManager.redo()
        #expect(doc.redactions[0].style == .pixelate)
    }

    @Test("全类型标注增删改与撤销重做保持顺序一致")
    func annotationCRUDUndoRedo() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        let rectID = UUID()
        let ellipseID = UUID()
        let arrowID = UUID()

        let rect = Annotation.rect(
            id: rectID,
            bounds: PixelRect(x: 10, y: 10, width: 40, height: 30),
            style: AnnotationStyle(strokeColor: .red, lineWidth: 3)
        )
        let ellipse = Annotation.ellipse(
            id: ellipseID,
            bounds: PixelRect(x: 60, y: 20, width: 50, height: 40),
            style: AnnotationStyle(strokeColor: .blue, lineWidth: 2, fillColor: .yellow)
        )
        let arrow = Annotation.arrow(
            id: arrowID,
            start: CGPoint(x: 10, y: 100),
            end: CGPoint(x: 120, y: 120),
            style: AnnotationStyle(strokeColor: .green, lineWidth: 4)
        )

        doc.apply(.addAnnotation(rect))
        doc.apply(.addAnnotation(ellipse))
        doc.apply(.addAnnotation(arrow))
        #expect(doc.annotations.map(\.id) == [rectID, ellipseID, arrowID])

        // 修改中间的椭圆标注
        let movedEllipse = ellipse.translated(by: CGPoint(x: 15, y: 5))
        doc.apply(.updateAnnotation(movedEllipse))
        #expect(doc.annotations[1] == movedEllipse)

        // 删除中间标注后再撤销，应还原到原索引位置
        doc.apply(.removeAnnotation(ellipseID))
        #expect(doc.annotations.map(\.id) == [rectID, arrowID])

        doc.undoManager.undo()
        #expect(doc.annotations.map(\.id) == [rectID, ellipseID, arrowID])
        #expect(doc.annotations[1] == movedEllipse)

        // 再撤销一次回到修改前的椭圆
        doc.undoManager.undo()
        #expect(doc.annotations[1] == ellipse)

        // 重做恢复修改后的椭圆与删除操作
        doc.undoManager.redo()
        #expect(doc.annotations[1] == movedEllipse)
        doc.undoManager.redo()
        #expect(doc.annotations.map(\.id) == [rectID, arrowID])
    }

    @Test("performGroupedEdits 将多次连续编辑合并为单步撤销和重做")
    func groupedEditsSingleUndoStep() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        let a1 = Annotation.pen(
            id: UUID(),
            points: [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 25), CGPoint(x: 35, y: 30)],
            style: .default
        )
        let a2 = Annotation.text(
            id: UUID(),
            origin: CGPoint(x: 40, y: 40),
            content: "Hello Blink",
            style: AnnotationStyle(strokeColor: .white, fontSize: 20, fillColor: .black)
        )
        let r1 = RedactionItem(
            regions: [PixelRect(x: 50, y: 50, width: 40, height: 20)],
            style: .gaussianBlur
        )

        doc.performGroupedEdits {
            doc.apply(.setCropRect(PixelRect(x: 10, y: 10, width: 150, height: 120)))
            doc.apply(.addAnnotation(a1))
            doc.performGroupedEdits {
                doc.apply(.addAnnotation(a2))
                doc.apply(.addRedaction(r1))
            }
        }

        #expect(doc.cropRect == PixelRect(x: 10, y: 10, width: 150, height: 120))
        #expect(doc.annotations.count == 2)
        #expect(doc.redactions.count == 1)

        // 单步撤销应完整回滚全部四项编辑
        doc.undoManager.undo()
        #expect(doc.cropRect == doc.frame.fullPixelRect)
        #expect(doc.annotations.isEmpty)
        #expect(doc.redactions.isEmpty)

        // 单步重做应完整恢复全部四项编辑
        doc.undoManager.redo()
        #expect(doc.cropRect == PixelRect(x: 10, y: 10, width: 150, height: 120))
        #expect(doc.annotations.count == 2)
        #expect(doc.redactions.count == 1)
    }

    @Test("nextCounterNumber 自动递增并与撤销及删除联动")
    func nextCounterNumberProgression() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        #expect(doc.nextCounterNumber() == 1)

        let c1 = Annotation.counter(id: UUID(), center: CGPoint(x: 20, y: 20), number: doc.nextCounterNumber(), style: .default)
        doc.apply(.addAnnotation(c1))
        #expect(doc.nextCounterNumber() == 2)

        let c2 = Annotation.counter(id: UUID(), center: CGPoint(x: 50, y: 20), number: doc.nextCounterNumber(), style: .default)
        doc.apply(.addAnnotation(c2))
        #expect(doc.nextCounterNumber() == 3)

        // 撤销第 2 个序号后应回退到 2
        doc.undoManager.undo()
        #expect(doc.nextCounterNumber() == 2)

        // 重做恢复后删除第 1 个序号，最大值仍为 2，下一个应为 3
        doc.undoManager.redo()
        doc.apply(.removeAnnotation(c1.id))
        #expect(doc.nextCounterNumber() == 3)
    }

    @Test("replaceSuggestions 按 SuggestionID 保留手动开关状态且不破坏手动打码")
    func replaceSuggestionsPreservesManualToggleAndManualRedactions() throws {
        let doc = CaptureDocument(frame: makeDummyFrame())

        // 1. 先添加一个用户手动绘制的打码项
        let manualItem = RedactionItem(
            regions: [PixelRect(x: 5, y: 5, width: 30, height: 15)],
            style: .pixelate
        )
        doc.apply(.addRedaction(manualItem))

        // 2. 首次写入两条自动检测建议
        let sidPhone = SuggestionID("rule:phone:line1")
        let sidEmail = SuggestionID("rule:email:line2")
        let sPhone = RedactionSuggestion(
            id: sidPhone,
            regions: [PixelRect(x: 20, y: 40, width: 80, height: 18)],
            category: .phone,
            source: .rule(ruleID: "phone"),
            style: .solidBlock,
            reason: "phone number",
            isEnabled: true
        )
        let sEmail = RedactionSuggestion(
            id: sidEmail,
            regions: [PixelRect(x: 20, y: 70, width: 90, height: 18)],
            category: .email,
            source: .rule(ruleID: "email"),
            style: .pixelate,
            reason: "email address",
            isEnabled: true
        )

        doc.apply(.replaceSuggestions([sPhone, sEmail]))
        #expect(doc.redactions.count == 3)
        #expect(doc.redactions.contains(where: { $0.id == manualItem.id && $0.isManual }))

        // 3. 用户手动关闭手机号建议，并修改邮箱建议的样式
        let phoneItem = try #require(doc.redaction(for: sidPhone))
        let emailItem = try #require(doc.redaction(for: sidEmail))
        doc.apply(.setRedactionEnabled(phoneItem.id, false))
        doc.apply(.setRedactionStyle(emailItem.id, .gaussianBlur))

        // 4. 重跑打码（新增语义建议，且新建议默认 isEnabled = true）
        let sidName = SuggestionID("semantic:name:line3")
        let sName = RedactionSuggestion(
            id: sidName,
            regions: [PixelRect(x: 20, y: 100, width: 60, height: 18)],
            category: .personName,
            source: .semantic(engineID: "apple.fm"),
            style: .solidBlock,
            reason: "person name",
            isEnabled: true
        )
        doc.apply(.replaceSuggestions([sPhone, sEmail, sName]))

        // 手动打码完整保留
        #expect(doc.redactions.contains(where: { $0.id == manualItem.id && $0.isManual }))
        // 手机号建议保留用户手动关闭状态及原 UUID
        let updatedPhone = try #require(doc.redaction(for: sidPhone))
        #expect(updatedPhone.id == phoneItem.id)
        #expect(updatedPhone.isEnabled == false)
        #expect(updatedPhone.category == .phone)
        #expect(updatedPhone.reason == "phone number")
        // 邮箱建议保留用户调整后的样式
        let updatedEmail = try #require(doc.redaction(for: sidEmail))
        #expect(updatedEmail.style == .gaussianBlur)
        // 新增建议按默认开启生效
        let addedName = try #require(doc.redaction(for: sidName))
        #expect(addedName.isEnabled == true)
        #expect(addedName.source == .semantic(engineID: "apple.fm"))

        // 5. 撤销 replaceSuggestions 应回退到仅含前两条建议，同时保留手动打码项
        doc.undoManager.undo()
        #expect(doc.redactions.count == 3)
        #expect(doc.redaction(for: sidName) == nil)
        #expect(doc.redactions.contains(where: { $0.id == manualItem.id }))
    }

    @Test("highlightedSuggestionID 不进入撤销栈")
    func highlightedSuggestionNotUndoable() {
        let doc = CaptureDocument(frame: makeDummyFrame())
        #expect(doc.undoManager.canUndo == false)

        doc.highlightedSuggestionID = SuggestionID("rule:phone:1")
        #expect(doc.highlightedSuggestionID == SuggestionID("rule:phone:1"))
        #expect(doc.undoManager.canUndo == false)
    }

    @Test("RGBAColor 与 AnnotationStyle 编解码及标注命中测试准确")
    func styleCodableAndAnnotationHitTest() throws {
        let style = AnnotationStyle(strokeColor: .purple, lineWidth: 5, fontSize: 18, fillColor: .yellow)
        let data = try JSONEncoder().encode(style)
        let decoded = try JSONDecoder().decode(AnnotationStyle.self, from: data)
        #expect(decoded == style)
        #expect(RGBAColor.presets.count == 8)

        let rectAnn = Annotation.rect(
            id: UUID(),
            bounds: PixelRect(x: 20, y: 20, width: 100, height: 80),
            style: AnnotationStyle(strokeColor: .red, lineWidth: 4)
        )
        // 边框命中，空心矩形内部中心不命中
        #expect(rectAnn.hitTest(point: CGPoint(x: 20, y: 50), tolerance: 6))
        #expect(rectAnn.hitTest(point: CGPoint(x: 70, y: 60), tolerance: 6) == false)

        let arrowAnn = Annotation.arrow(
            id: UUID(),
            start: CGPoint(x: 10, y: 10),
            end: CGPoint(x: 110, y: 10),
            style: .default
        )
        #expect(arrowAnn.hitTest(point: CGPoint(x: 60, y: 13), tolerance: 6))
        #expect(arrowAnn.hitTest(point: CGPoint(x: 60, y: 40), tolerance: 6) == false)

        let counterAnn = Annotation.counter(
            id: UUID(),
            center: CGPoint(x: 80, y: 80),
            number: 1,
            style: .default
        )
        #expect(counterAnn.hitTest(point: CGPoint(x: 85, y: 82), tolerance: 4))
        #expect(counterAnn.hitTest(point: CGPoint(x: 140, y: 80), tolerance: 4) == false)
    }
}
