import CoreGraphics
import Foundation
import MosaCore

// MARK: - OCR 契约

public struct OCRLine: Sendable, Hashable {
    public let index: Int
    public let text: String
    public let bounds: PixelRect

    public init(index: Int, text: String, bounds: PixelRect) {
        self.index = index
        self.text = text
        self.bounds = bounds
    }
}

public struct OCRResult: Sendable, Hashable {
    public let imageSize: CGSize
    public let lines: [OCRLine]

    public init(imageSize: CGSize, lines: [OCRLine]) {
        self.imageSize = imageSize
        self.lines = lines
    }
}

// MARK: - 可插拔语义打码引擎契约

public struct EngineID: Sendable, Hashable, Codable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public static let foundationModels = EngineID("apple.foundation-models")
    public static let mlxText = EngineID("mlx.text")
}

public enum EngineAvailability: Sendable, Equatable {
    case available
    case unavailable(reason: String)
}

public struct NumberedLine: Sendable, Hashable {
    public let index: Int
    public let text: String

    public init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

public struct ResolvedPrompt: Sendable, Hashable {
    public let instructions: String
    public let presetBody: String
    public let customDirective: String?

    public init(instructions: String, presetBody: String, customDirective: String? = nil) {
        self.instructions = instructions
        self.presetBody = presetBody
        self.customDirective = customDirective
    }
}

public struct SemanticInput: Sendable, Hashable {
    public let lines: [NumberedLine]
    public let prompt: ResolvedPrompt

    public init(lines: [NumberedLine], prompt: ResolvedPrompt) {
        self.lines = lines
        self.prompt = prompt
    }
}

public struct SemanticFinding: Sendable, Hashable {
    public let lineIndex: Int
    public let exactText: String
    public let category: SensitiveCategory
    public let reason: String

    public init(
        lineIndex: Int,
        exactText: String,
        category: SensitiveCategory,
        reason: String
    ) {
        self.lineIndex = lineIndex
        self.exactText = exactText
        self.category = category
        self.reason = reason
    }
}

public protocol SemanticRedactionEngine: Sendable {
    var id: EngineID { get }
    func availability() async -> EngineAvailability
    func prewarm() async
    func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error>
}

// MARK: - 打码管线契约

public struct RedactionRequest: Sendable {
    public let image: CGImage
    public let cropRect: PixelRect
    public let preset: PromptPreset?
    public let customDirective: String?

    public init(
        image: CGImage,
        cropRect: PixelRect,
        preset: PromptPreset? = nil,
        customDirective: String? = nil
    ) {
        self.image = image
        self.cropRect = cropRect
        self.preset = preset
        self.customDirective = customDirective
    }
}

public enum RedactionStage: Sendable, Equatable {
    case fast
    case semantic
}

public struct RedactionSummary: Sendable, Equatable {
    public let totalCount: Int
    public let unlocatedCount: Int
    public let durationMilliseconds: Int

    public init(totalCount: Int, unlocatedCount: Int, durationMilliseconds: Int) {
        self.totalCount = totalCount
        self.unlocatedCount = unlocatedCount
        self.durationMilliseconds = durationMilliseconds
    }
}

public enum RedactionEvent: Sendable {
    case ocrCompleted(OCRResult)
    case suggestions([RedactionSuggestion], stage: RedactionStage)
    case degraded(reason: String)
    case finished(RedactionSummary)
}

public protocol RedactionPipeline: Sendable {
    func run(_ request: RedactionRequest) -> AsyncThrowingStream<RedactionEvent, Error>
}

/// Phase 0 占位管线（Phase 2 替换为 Vision OCR + 快速通道 + Foundation Models 实现）。
public actor PlaceholderRedactionPipeline: RedactionPipeline {
    public init() {}

    public nonisolated func run(_ request: RedactionRequest) -> AsyncThrowingStream<RedactionEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.finished(RedactionSummary(totalCount: 0, unlocatedCount: 0, durationMilliseconds: 0)))
            continuation.finish()
        }
    }
}
