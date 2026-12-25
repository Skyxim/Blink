import CoreGraphics
import Testing
@testable import BlinkUI

@Suite("截图选区边缘缩放")
@MainActor
struct OverlayResizeTests {
    let rect = CGRect(x: 100, y: 100, width: 240, height: 160)
    let bounds = CGRect(x: 0, y: 0, width: 500, height: 400)

    @Test func entireEdgesAndCorners() {
        for x in [120.0, 165, 220, 290, 320] {
            #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: x, y: 103), in: rect) == .top)
            #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: x, y: 264), in: rect) == .bottom)
        }
        for y in [120.0, 150, 180, 230, 245] {
            #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: 96, y: y), in: rect) == .left)
            #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: 336, y: y), in: rect) == .right)
        }
        #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: 103, y: 103), in: rect) == .topLeft)
        #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: 337, y: 257), in: rect) == .bottomRight)
        #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: 150, y: 150), in: rect) == nil)
        #expect(OverlayResizeHandle.hitTest(at: CGPoint(x: 80, y: 150), in: rect) == nil)
    }

    @Test func draggingDoesNotJumpAndRespectsAxis() {
        let start = CGPoint(x: 104, y: 143)
        let handle = OverlayResizeHandle.left
        #expect(handle.resizedRect(initialRect: rect, startViewPoint: start, cursorPoint: start, bounds: bounds) == rect)
        #expect(handle.resizedRect(initialRect: rect, startViewPoint: start, cursorPoint: CGPoint(x: 84, y: 170), bounds: bounds) == CGRect(x: 80, y: 100, width: 260, height: 160))
        let corner = OverlayResizeHandle.topLeft
        let cornerStart = CGPoint(x: 104, y: 103)
        #expect(corner.resizedRect(initialRect: rect, startViewPoint: cornerStart, cursorPoint: CGPoint(x: 84, y: 83), bounds: bounds) == CGRect(x: 80, y: 80, width: 260, height: 180))
    }
}
