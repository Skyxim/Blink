import AppKit
import CoreGraphics
import Foundation
import ImageIO
import BlinkCore
import UniformTypeIdentifiers

/// 图像文件导出格式。
public nonisolated enum ExportFormat: String, Sendable, CaseIterable, Codable, Hashable {
    case png
    case jpeg
    case heic

    /// 对应的系统统一类型标识（UTType）。
    public var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        }
    }

    /// 默认文件扩展名。
    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .heic: "heic"
        }
    }

    /// 从 `BlinkCore.ExportImageFormat` 转换。
    public init(_ imageFormat: ExportImageFormat) {
        switch imageFormat {
        case .png: self = .png
        case .jpeg: self = .jpeg
        case .heic: self = .heic
        }
    }
}

/// 文档导出错误。
public nonisolated enum DocumentExportError: Error, Sendable, Equatable {
    case pngEncodingFailed
    case pasteboardWriteFailed
    case imageDestinationCreationFailed
    case imageEncodingFailed
}

/// 负责将扁平化文档图像写入系统剪贴板、文件或生成贴图用 `NSImage`。
@MainActor
public struct DocumentExporter {
    private let renderer: DocumentRenderer

    public init(renderer: DocumentRenderer = DocumentRenderer()) {
        self.renderer = renderer
    }

    /// 将指定像素图像编码为不含 EXIF/敏感元数据的扁平化图像数据。
    public func encode(
        image: CGImage,
        format: ExportFormat,
        compressionQuality: CGFloat = 0.92
    ) throws -> Data {
        let preparedImage = Self.prepareImage(image, for: format)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            BlinkLog.canvas.error("failed to create cgimagedestination for data export")
            throw DocumentExportError.imageDestinationCreationFailed
        }

        let properties = Self.cleanExportProperties(format: format, compressionQuality: compressionQuality)
        CGImageDestinationAddImage(destination, preparedImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            BlinkLog.canvas.error("failed to finalize image encoding for format \(format.rawValue)")
            throw format == .png ? DocumentExportError.pngEncodingFailed : DocumentExportError.imageEncodingFailed
        }

        return data as Data
    }

    /// 将指定像素图像以 PNG 格式写入系统剪贴板。
    public func copyToPasteboard(_ image: CGImage) throws {
        let pngData = try encode(image: image, format: .png)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let written = pasteboard.setData(pngData, forType: .png)
        guard written else {
            BlinkLog.canvas.error("failed to write png data to general pasteboard")
            throw DocumentExportError.pasteboardWriteFailed
        }
    }

    /// 渲染扁平化裁切图像并以 PNG 写入系统剪贴板。
    public func copyToPasteboard(document: CaptureDocument) throws {
        let exported = renderer.renderExportImage(document: document)
        try copyToPasteboard(exported)
    }

    /// 渲染扁平化裁切图像并通过 `CGImageDestination` 写入磁盘（不附带 EXIF/敏感元数据）。
    public func save(
        document: CaptureDocument,
        to url: URL,
        format: ExportFormat,
        compressionQuality: CGFloat = 0.92
    ) throws {
        let exported = Self.prepareImage(renderer.renderExportImage(document: document), for: format)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            BlinkLog.canvas.error("failed to create cgimagedestination at url \(url.lastPathComponent)")
            throw DocumentExportError.imageDestinationCreationFailed
        }

        let properties = Self.cleanExportProperties(format: format, compressionQuality: compressionQuality)
        CGImageDestinationAddImage(destination, exported, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            BlinkLog.canvas.error("failed to finalize image export to \(url.lastPathComponent)")
            throw DocumentExportError.imageEncodingFailed
        }
    }

    /// 生成供贴图窗口使用的扁平化 `NSImage`（按原屏幕像素倍率折算逻辑点尺寸）。
    public func makePinImage(document: CaptureDocument) -> NSImage {
        let exported = renderer.renderExportImage(document: document)
        let scale = max(1.0, document.frame.geometry.backingScaleFactor)
        let pointSize = NSSize(
            width: CGFloat(exported.width) / scale,
            height: CGFloat(exported.height) / scale
        )
        return NSImage(cgImage: exported, size: pointSize)
    }

    /// JPEG 等不支持透明通道的格式在写入前转为不透明 RGB 位图，避免编码器告警。
    private static func prepareImage(_ image: CGImage, for format: ExportFormat) -> CGImage {
        guard format == .jpeg else { return image }
        let alphaInfo = image.alphaInfo
        if alphaInfo == .none || alphaInfo == .noneSkipFirst || alphaInfo == .noneSkipLast {
            return image
        }
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return image
        }
        context.setFillColor(RGBAColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage() ?? image
    }

    /// 构造纯净导出属性，仅包含必要的压缩质量参数，不附加任何 EXIF/GPS/XMP 元数据。
    private static func cleanExportProperties(
        format: ExportFormat,
        compressionQuality: CGFloat
    ) -> [CFString: Any] {
        guard format == .jpeg || format == .heic else { return [:] }
        return [
            kCGImageDestinationLossyCompressionQuality: min(max(compressionQuality, 0.1), 1.0),
        ]
    }
}
