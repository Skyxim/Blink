import AppKit
import CoreGraphics
import Foundation
import BlinkCanvas
import BlinkCore
import BlinkRedaction
import UniformTypeIdentifiers

// MARK: - 敏感类别与打码样式中文文案

public extension SensitiveCategory {
    /// 面向界面展示的中文类别名称。
    var localizedDisplayName: String {
        switch self {
        case .face: "人脸"
        case .barcode: "二维码/条码"
        case .personName: "人名"
        case .address: "地址"
        case .phone: "手机号"
        case .email: "邮箱"
        case .idNumber: "证件号"
        case .financial: "财务/卡号"
        case .credential: "密钥/凭证"
        case .internalHost: "IP/主机"
        case .organization: "组织机构"
        case .custom: "自定义"
        }
    }

    /// 类别对应的 SF Symbol 图标名。
    var symbolName: String {
        switch self {
        case .face: "person.crop.circle"
        case .barcode: "qrcode"
        case .personName: "person.text.rectangle"
        case .address: "mappin.and.ellipse"
        case .phone: "phone"
        case .email: "envelope"
        case .idNumber: "person.badge.shield.checkmark"
        case .financial: "creditcard"
        case .credential: "key.fill"
        case .internalHost: "network"
        case .organization: "building.2"
        case .custom: "tag"
        }
    }
}

public extension DetectionSource {
    /// 面向界面展示的检测来源标签。
    var localizedDisplayName: String {
        switch self {
        case .face: "视觉·人脸"
        case .barcode: "视觉·码"
        case let .rule(ruleID):
            ruleID == "nl.ner" ? "本地实体" : "规则"
        case .keyword: "自定义"
        case let .semantic(engineID):
            if engineID == EngineID.openAIDecisions.rawValue || engineID == EngineID.geminiDecisions.rawValue {
                "云端决策"
            } else {
                "AI 语义"
            }
        }
    }

    /// 是否来自语义大模型通道。
    var isSemantic: Bool {
        if case .semantic = self { return true }
        return false
    }

    /// 是否来自视觉检测通道（人脸/条码）。
    var isVisual: Bool {
        switch self {
        case .face, .barcode: true
        default: false
        }
    }
}

public extension EngineID {
    /// 面向界面展示的语义引擎中文名称。
    var localizedDisplayName: String {
        switch self {
        case .foundationModels:
            "Apple Foundation Models"
        case .mlxText:
            "内嵌离线模型 (MLX)"
        case .openAICompatible:
            "OpenAI 兼容 API"
        case .openAIDecisions:
            "OpenAI 决策 API"
        case .geminiDecisions:
            "Gemini 决策 API"
        case .router:
            "自动路由"
        default:
            rawValue
        }
    }
}

public extension Int64 {
    /// 面向界面展示的磁盘体积文案（如 `1.1 GB`）。
    var formattedByteSize: String {
        ByteCountFormatter.string(fromByteCount: Swift.max(0, self), countStyle: .file)
    }
}

public extension RedactionStyle {
    /// 全部打码样式顺序列表。
    static let allDisplayCases: [RedactionStyle] = [.pixelate, .gaussianBlur, .solidBlock]

    /// 面向界面展示的中文样式名。
    var localizedDisplayName: String {
        switch self {
        case .solidBlock: "纯色块"
        case .pixelate: "马赛克"
        case .gaussianBlur: "高斯模糊"
        }
    }

    /// 样式对应的 SF Symbol 图标名。
    var symbolName: String {
        switch self {
        case .solidBlock: "rectangle.fill"
        case .pixelate: "checkerboard.rectangle"
        case .gaussianBlur: "drop.halffull"
        }
    }
}

// MARK: - 导出与保存辅助

/// 文件保存结果（包含失败自动回退剪贴板路径）。
public enum BlinkSaveOutcome: Sendable, Equatable {
    case saved(URL)
    case cancelled
    case fallbackToPasteboard(reason: String)
    case failed(reason: String)
}

/// 统一的截图保存、剪贴板读写与错误回退工具。
@MainActor
public enum BlinkExportHelper {
    /// 生成带时间戳的默认截图文件名。
    public static func defaultFileName(format: ExportImageFormat, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "Blink_\(formatter.string(from: date)).\(format.fileExtension)"
    }

    /// 弹出 `NSSavePanel` 保存文档；保存失败时自动回退到剪贴板。
    public static func saveWithPanel(
        document: CaptureDocument,
        exporter: DocumentExporter,
        settings: AppSettings,
        parentWindow: NSWindow? = nil
    ) -> BlinkSaveOutcome {
        let exportFormat = ExportFormat(settings.defaultExportFormat)
        let panel = NSSavePanel()
        panel.title = "保存截图"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [exportFormat.utType]
        panel.nameFieldStringValue = defaultFileName(format: settings.defaultExportFormat)
        if FileManager.default.fileExists(atPath: settings.defaultSaveDirectoryPath) {
            panel.directoryURL = settings.defaultSaveDirectoryURL
        }

        // 确保保存面板浮于遮罩窗口之上可见。
        if let parentWindow, parentWindow.level.rawValue >= NSWindow.Level.screenSaver.rawValue {
            panel.level = NSWindow.Level(rawValue: parentWindow.level.rawValue + 2)
        }

        NSApp.activate()
        let response = panel.runModal()
        guard response == .OK, let targetURL = panel.url else {
            return .cancelled
        }

        let resolvedFormat = resolveFormat(for: targetURL, fallback: exportFormat)
        do {
            try exporter.save(document: document, to: targetURL, format: resolvedFormat)
            BlinkLog.ui.info("saved document to \(targetURL.lastPathComponent)")
            return .saved(targetURL)
        } catch {
            BlinkLog.ui.error("failed to save document to disk: \(error.localizedDescription)")
            return fallbackCopyToPasteboard(document: document, exporter: exporter, originalError: error)
        }
    }

    /// 快速保存文档至默认保存目录；若目录不可写则自动回退到剪贴板。
    public static func quickSave(
        document: CaptureDocument,
        exporter: DocumentExporter,
        settings: AppSettings
    ) -> BlinkSaveOutcome {
        let exportFormat = ExportFormat(settings.defaultExportFormat)
        let directory = settings.defaultSaveDirectoryURL
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = uniqueFileURL(
                in: directory,
                baseFileName: defaultFileName(format: settings.defaultExportFormat)
            )
            try exporter.save(document: document, to: url, format: exportFormat)
            BlinkLog.ui.info("quick saved document to \(url.lastPathComponent)")
            return .saved(url)
        } catch {
            BlinkLog.ui.error("quick save failed: \(error.localizedDescription)")
            return fallbackCopyToPasteboard(document: document, exporter: exporter, originalError: error)
        }
    }

    /// 弹出 `NSSavePanel` 保存纯图像（用于剪贴板贴图窗口）。
    public static func saveImageWithPanel(
        _ image: CGImage,
        exporter: DocumentExporter,
        settings: AppSettings
    ) -> BlinkSaveOutcome {
        let exportFormat = ExportFormat(settings.defaultExportFormat)
        let panel = NSSavePanel()
        panel.title = "保存贴图"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [exportFormat.utType]
        panel.nameFieldStringValue = defaultFileName(format: settings.defaultExportFormat)
        if FileManager.default.fileExists(atPath: settings.defaultSaveDirectoryPath) {
            panel.directoryURL = settings.defaultSaveDirectoryURL
        }

        NSApp.activate()
        guard panel.runModal() == .OK, let targetURL = panel.url else {
            return .cancelled
        }

        let resolvedFormat = resolveFormat(for: targetURL, fallback: exportFormat)
        do {
            let data = try exporter.encode(image: image, format: resolvedFormat)
            try data.write(to: targetURL, options: [.atomic])
            BlinkLog.ui.info("saved pin image to \(targetURL.lastPathComponent)")
            return .saved(targetURL)
        } catch {
            BlinkLog.ui.error("failed to save pin image: \(error.localizedDescription)")
            do {
                try exporter.copyToPasteboard(image)
                return .fallbackToPasteboard(reason: "保存路径不可写，已自动复制到剪贴板")
            } catch {
                return .failed(reason: "保存失败：\(error.localizedDescription)")
            }
        }
    }

    /// 从系统剪贴板读取图像（供 F3 贴图剪贴板使用）。
    public static func readPasteboardImage() -> CGImage? {
        let pasteboard = NSPasteboard.general
        if let image = NSImage(pasteboard: pasteboard),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            return cgImage
        }
        if let pngData = pasteboard.data(forType: .png),
           let image = NSImage(data: pngData),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            return cgImage
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let image = NSImage(data: tiffData),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            return cgImage
        }
        return nil
    }

    /// 将纯文本写入系统剪贴板。
    @discardableResult
    public static func copyTextToPasteboard(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    /// 将任意纯 `CGImage` 包装为独立 `CaptureDocument`，便于从剪贴板贴图进入辅助窗口编辑。
    public static func makeSyntheticDocument(from image: CGImage) -> CaptureDocument {
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let widthPt = CGFloat(image.width) / scale
        let heightPt = CGFloat(image.height) / scale
        let primaryHeight = NSScreen.screens.first?.frame.height ?? heightPt
        let geometry = DisplayGeometry(
            displayID: CGMainDisplayID(),
            globalFrame: GlobalScreenRect(x: 0, y: 0, width: widthPt, height: heightPt),
            primaryDisplayHeight: primaryHeight,
            backingScaleFactor: scale
        )
        let frame = CapturedFrame(
            displayID: CGMainDisplayID(),
            image: image,
            geometry: geometry,
            windows: []
        )
        return CaptureDocument(frame: frame)
    }

    private static func fallbackCopyToPasteboard(
        document: CaptureDocument,
        exporter: DocumentExporter,
        originalError: Error
    ) -> BlinkSaveOutcome {
        do {
            try exporter.copyToPasteboard(document: document)
            return .fallbackToPasteboard(reason: "保存失败，已自动回退复制到剪贴板")
        } catch {
            return .failed(reason: "保存失败：\(originalError.localizedDescription)")
        }
    }

    private static func resolveFormat(for url: URL, fallback: ExportFormat) -> ExportFormat {
        switch url.pathExtension.lowercased() {
        case "png": .png
        case "jpg", "jpeg": .jpeg
        case "heic", "heif": .heic
        default: fallback
        }
    }

    private static func uniqueFileURL(in directory: URL, baseFileName: String) -> URL {
        let candidate = directory.appendingPathComponent(baseFileName, isDirectory: false)
        guard FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) else {
            return candidate
        }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        for suffix in 2...999 {
            let next = directory.appendingPathComponent("\(stem)_\(suffix).\(ext)", isDirectory: false)
            if !FileManager.default.fileExists(atPath: next.path(percentEncoded: false)) {
                return next
            }
        }
        return directory.appendingPathComponent("\(stem)_\(UUID().uuidString.prefix(6)).\(ext)", isDirectory: false)
    }
}

// MARK: - 系统设置跳转

@MainActor
public enum BlinkSystemSettingsHelper {
    public static func openScreenCapturePrivacy() {
        openURLString("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    public static func openAccessibilityPrivacy() {
        openURLString("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    public static func openAppleIntelligenceSettings() {
        openURLString("x-apple.systempreferences:com.apple.Siri-Settings.extension")
    }

    private static func openURLString(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }
}
