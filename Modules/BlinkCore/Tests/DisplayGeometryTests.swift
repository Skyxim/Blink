import CoreGraphics
import Testing
@testable import BlinkCore

@Suite("坐标空间换算测试")
struct DisplayGeometryTests {
    @Test("全局坐标与 AppKit 坐标互转保持一致")
    func globalAndAppKitRoundTrip() {
        let geometry = DisplayGeometry(
            displayID: 1,
            globalFrame: GlobalScreenRect(x: 0, y: 0, width: 1440, height: 900),
            primaryDisplayHeight: 900,
            backingScaleFactor: 2.0
        )

        let global = GlobalScreenRect(x: 100, y: 120, width: 300, height: 200)
        let appKit = geometry.toAppKit(global)
        #expect(appKit.rect == CGRect(x: 100, y: 580, width: 300, height: 200))
        #expect(geometry.toGlobal(appKit) == global)
    }

    @Test("副屏混合 DPI 下全局坐标与像素坐标互转准确")
    func secondaryDisplayPixelMapping() {
        let secondary = DisplayGeometry(
            displayID: 2,
            globalFrame: GlobalScreenRect(x: 1440, y: -180, width: 1920, height: 1080),
            primaryDisplayHeight: 900,
            backingScaleFactor: 1.5
        )

        let global = GlobalScreenRect(x: 1540, y: -80, width: 200, height: 100)
        let pixel = secondary.toPixel(global)
        #expect(pixel.rect == CGRect(x: 150, y: 150, width: 300, height: 150))
        #expect(secondary.toGlobal(pixel) == global)
    }

    @Test("Vision 归一化坐标正确转换为左上原点像素坐标")
    func visionNormalizedToPixel() {
        let normalized = NormalizedRect(CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.25))
        let pixel = normalized.toPixelRect(imageSize: CGSize(width: 1000, height: 800))
        #expect(abs(pixel.rect.origin.x - 100) < 0.001)
        #expect(abs(pixel.rect.origin.y - 440) < 0.001)
        #expect(abs(pixel.rect.size.width - 500) < 0.001)
        #expect(abs(pixel.rect.size.height - 200) < 0.001)
    }
}
