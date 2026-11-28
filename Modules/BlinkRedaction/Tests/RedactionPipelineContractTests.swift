import CoreGraphics
import BlinkCore
import Testing
@testable import BlinkRedaction

@Suite("RedactionPipeline 契约测试")
struct RedactionPipelineContractTests {
    @Test("占位打码管线可正常结束事件流")
    func placeholderPipelineFinishes() async throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: 16,
            height: 16,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let image = context.makeImage()!

        let pipeline = PlaceholderRedactionPipeline()
        let request = RedactionRequest(
            image: image,
            cropRect: PixelRect(x: 0, y: 0, width: 16, height: 16)
        )

        var summary: RedactionSummary?
        for try await event in pipeline.run(request) {
            if case let .finished(result) = event {
                summary = result
            }
        }
        #expect(summary == RedactionSummary(totalCount: 0, unlocatedCount: 0, durationMilliseconds: 0))
    }
}
