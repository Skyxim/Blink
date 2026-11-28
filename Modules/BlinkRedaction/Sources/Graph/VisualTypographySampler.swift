import CoreGraphics
import Foundation
import BlinkCore

/// 轻量纯 CPU 视觉排版采样器（零内容分析）：
/// 将定格图缩放到小尺寸 RGBA8 缓冲区（最长边 ≤ 768 px），在 1–2 ms 内完成：
/// 1. 每个文本节点的前景/局部背景对比度与量化底色桶（区分浅灰次要标签与深色正文、侧栏底色与主区底色）；
/// 2. 两节点之间是否存在明显分隔线或底色跃变（屏障判定）。
public struct VisualTypographySampler: Sendable {
    private let width: Int
    private let height: Int
    private let scaleX: CGFloat
    private let scaleY: CGFloat
    private let originX: CGFloat
    private let originY: CGFloat
    private let pixels: [UInt8]

    /// 从原图和裁剪区域构建一次性只读像素采样快照；若 `image` 为 `nil` 或无法光栅化则返回 `nil`。
    public init?(image: CGImage?, cropRect: PixelRect, maxDimension: Int = 768) {
        guard let image else { return nil }
        let fullSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        let effective = cropRect.clamped(to: fullSize)
        guard effective.rect.width >= 2, effective.rect.height >= 2 else { return nil }

        // 裁剪出目标区域并缩放到轻量缓冲区，控制整图采样在 ~1 ms 级别。
        let cgCrop = effective.rect.integral
        guard let cropped = image.cropping(to: cgCrop) else { return nil }

        let longest = max(cropped.width, cropped.height)
        let downScale = longest > maxDimension ? CGFloat(maxDimension) / CGFloat(longest) : 1.0
        let targetW = max(2, Int((CGFloat(cropped.width) * downScale).rounded()))
        let targetH = max(2, Int((CGFloat(cropped.height) * downScale).rounded()))

        var buffer = [UInt8](repeating: 0, count: targetW * targetH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        let rendered: Bool = buffer.withUnsafeMutableBytes { rawPtr in
            guard let baseAddress = rawPtr.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: targetW,
                      height: targetH,
                      bitsPerComponent: 8,
                      bytesPerRow: targetW * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  )
            else {
                return false
            }
            context.interpolationQuality = .low
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return true
        }
        guard rendered else { return nil }

        width = targetW
        height = targetH
        originX = effective.rect.minX
        originY = effective.rect.minY
        scaleX = CGFloat(targetW) / effective.rect.width
        scaleY = CGFloat(targetH) / effective.rect.height
        pixels = buffer
    }

    /// 采样单个节点包围盒的前景/背景对比度与局部背景色桶。
    public func sampleTypography(for bounds: PixelRect) -> NodeTypography {
        let minX = clampX(bounds.rect.minX)
        let maxX = clampX(bounds.rect.maxX)
        let minY = clampY(bounds.rect.minY)
        let maxY = clampY(bounds.rect.maxY)
        guard maxX > minX, maxY > minY else { return .default }

        // 1. 采样外围 1px 边界作为局部背景估计。
        let borderMinX = max(0, minX - 1)
        let borderMaxX = min(width - 1, maxX + 1)
        let borderMinY = max(0, minY - 1)
        let borderMaxY = min(height - 1, maxY + 1)

        var bgR = 0
        var bgG = 0
        var bgB = 0
        var bgCount = 0

        let stepX = max(1, (borderMaxX - borderMinX) / 8)
        var x = borderMinX
        while x <= borderMaxX {
            accumulatePixel(x: x, y: borderMinY, r: &bgR, g: &bgG, b: &bgB, count: &bgCount)
            accumulatePixel(x: x, y: borderMaxY, r: &bgR, g: &bgG, b: &bgB, count: &bgCount)
            x += stepX
        }
        let stepY = max(1, (borderMaxY - borderMinY) / 4)
        var y = borderMinY
        while y <= borderMaxY {
            accumulatePixel(x: borderMinX, y: y, r: &bgR, g: &bgG, b: &bgB, count: &bgCount)
            accumulatePixel(x: borderMaxX, y: y, r: &bgR, g: &bgG, b: &bgB, count: &bgCount)
            y += stepY
        }

        guard bgCount > 0 else { return .default }
        let avgR = bgR / bgCount
        let avgG = bgG / bgCount
        let avgB = bgB / bgCount
        let bgLum = luminance(r: avgR, g: avgG, b: avgB)

        // 量化背景色为粗粒度色桶（每通道步长 24），避免微小渐变误判为不同容器。
        let bucket = ((avgR / 24) << 10) | ((avgG / 24) << 5) | (avgB / 24)

        // 2. 在框内采样网格点，取与背景亮度差异最大的若干极值均值估算字形对比度。
        let innerStepX = max(1, (maxX - minX) / 12)
        let innerStepY = max(1, (maxY - minY) / 5)
        var diffs: [Float] = []
        diffs.reserveCapacity(48)

        var sy = minY
        while sy <= maxY {
            var sx = minX
            while sx <= maxX {
                let lum = pixelLuminance(x: sx, y: sy)
                diffs.append(abs(lum - bgLum))
                sx += innerStepX
            }
            sy += innerStepY
        }

        guard !diffs.isEmpty else {
            return NodeTypography(contrast: 0.75, backgroundLuminance: bgLum, backgroundBucket: bucket, isSampled: true)
        }
        diffs.sort(by: >)
        let topCount = max(1, min(6, diffs.count / 5))
        let contrast = diffs.prefix(topCount).reduce(0, +) / Float(topCount)

        return NodeTypography(
            contrast: contrast,
            backgroundLuminance: bgLum,
            backgroundBucket: bucket,
            isSampled: true
        )
    }

    /// 探测两个相邻矩形之间是否存在明显的横/竖分隔线（高对比窄条）。
    public func hasSeparatorLine(between first: PixelRect, and second: PixelRect, horizontalAxis: Bool) -> Bool {
        if horizontalAxis {
            // 左右两框之间探测竖直分隔线。
            let gapLeft = min(first.rect.maxX, second.rect.maxX)
            let gapRight = max(first.rect.minX, second.rect.minX)
            guard gapRight - gapLeft >= 3 else { return false }

            let yTop = clampY(max(first.rect.minY, second.rect.minY))
            let yBottom = clampY(min(first.rect.maxY, second.rect.maxY))
            guard yBottom - yTop >= 4 else { return false }

            let xStart = clampX(gapLeft + 1)
            let xEnd = clampX(gapRight - 1)
            guard xEnd >= xStart else { return false }

            // 沿中心 X 扫描每列像素，寻找与左右紧邻列亮度明显不同且竖向连贯的线条。
            let sampleRows = max(4, min(12, yBottom - yTop + 1))
            let stepY = max(1, (yBottom - yTop) / sampleRows)
            let scanStepX = max(1, (xEnd - xStart) / 16)

            var x = xStart
            while x <= xEnd {
                let leftNeighbor = max(0, x - 1)
                let rightNeighbor = min(width - 1, x + 1)
                var consistentLineHits = 0
                var totalChecked = 0
                var y = yTop
                while y <= yBottom {
                    let centerLum = pixelLuminance(x: x, y: y)
                    let surroundLum = (pixelLuminance(x: leftNeighbor, y: y) + pixelLuminance(x: rightNeighbor, y: y)) * 0.5
                    if abs(centerLum - surroundLum) >= 0.08 {
                        consistentLineHits += 1
                    }
                    totalChecked += 1
                    y += stepY
                }
                if totalChecked >= 4, Float(consistentLineHits) / Float(totalChecked) >= 0.80 {
                    return true
                }
                x += scanStepX
            }
            return false
        } else {
            // 上下两框之间探测水平分隔线。
            let gapTop = min(first.rect.maxY, second.rect.maxY)
            let gapBottom = max(first.rect.minY, second.rect.minY)
            guard gapBottom - gapTop >= 3 else { return false }

            let xLeft = clampX(max(first.rect.minX, second.rect.minX))
            let xRight = clampX(min(first.rect.maxX, second.rect.maxX))
            guard xRight - xLeft >= 6 else { return false }

            let yStart = clampY(gapTop + 1)
            let yEnd = clampY(gapBottom - 1)
            guard yEnd >= yStart else { return false }

            let sampleCols = max(5, min(16, xRight - xLeft + 1))
            let stepX = max(1, (xRight - xLeft) / sampleCols)
            let scanStepY = max(1, (yEnd - yStart) / 12)

            var y = yStart
            while y <= yEnd {
                let upNeighbor = max(0, y - 1)
                let downNeighbor = min(height - 1, y + 1)
                var consistentLineHits = 0
                var totalChecked = 0
                var x = xLeft
                while x <= xRight {
                    let centerLum = pixelLuminance(x: x, y: y)
                    let surroundLum = (pixelLuminance(x: x, y: upNeighbor) + pixelLuminance(x: x, y: downNeighbor)) * 0.5
                    if abs(centerLum - surroundLum) >= 0.08 {
                        consistentLineHits += 1
                    }
                    totalChecked += 1
                    x += stepX
                }
                if totalChecked >= 5, Float(consistentLineHits) / Float(totalChecked) >= 0.80 {
                    return true
                }
                y += scanStepY
            }
            return false
        }
    }

    // MARK: - 像素坐标与亮度辅助

    private func clampX(_ rawX: CGFloat) -> Int {
        let mapped = Int(((rawX - originX) * scaleX).rounded(.down))
        return min(max(mapped, 0), width - 1)
    }

    private func clampY(_ rawY: CGFloat) -> Int {
        let mapped = Int(((rawY - originY) * scaleY).rounded(.down))
        return min(max(mapped, 0), height - 1)
    }

    private func accumulatePixel(x: Int, y: Int, r: inout Int, g: inout Int, b: inout Int, count: inout Int) {
        let offset = (y * width + x) * 4
        r += Int(pixels[offset])
        g += Int(pixels[offset + 1])
        b += Int(pixels[offset + 2])
        count += 1
    }

    private func pixelLuminance(x: Int, y: Int) -> Float {
        let offset = (y * width + x) * 4
        return luminance(r: Int(pixels[offset]), g: Int(pixels[offset + 1]), b: Int(pixels[offset + 2]))
    }

    private func luminance(r: Int, g: Int, b: Int) -> Float {
        (0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)) / 255.0
    }
}
