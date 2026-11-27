import AppKit
import CoreGraphics
import Foundation
import MosaCore

/// 文档导出错误。
public enum DocumentExportError: Error, Sendable {
    case pngEncodingFailed
    case pasteboardWriteFailed
}

/// 负责将扁平化图像写入剪贴板或文件。
public struct DocumentExporter {
    public init() {}

    /// 将指定像素图像以 PNG 格式写入系统剪贴板。
    public func copyToPasteboard(_ image: CGImage) throws {
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
            throw DocumentExportError.pngEncodingFailed
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let written = pasteboard.setData(pngData, forType: .png)
        guard written else {
            throw DocumentExportError.pasteboardWriteFailed
        }
    }

    /// 导出文档底图至系统剪贴板（Phase 1 将切换为 DocumentRenderer 扁平化输出）。
    public func copyToPasteboard(document: CaptureDocument) throws {
        try copyToPasteboard(document.frame.image)
    }
}
