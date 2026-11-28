import Foundation
import BlinkRedaction

/// 内嵌离线 MLX 模型精选目录（面向 Apple Silicon 中文/双语隐私打码）。
public enum EmbeddedModelCatalog {
    /// 轻量极速：Qwen3 0.6B 4-bit 量化版。
    public static let qwen3_0_6B = EmbeddedModelDescriptor(
        id: "mlx-community/Qwen3-0.6B-4bit",
        displayName: "Qwen3 0.6B（轻量极速）",
        summary: "体积最小、响应极快，适合基础中文人名与组织名隐私识别。",
        estimatedSizeBytes: 420_000_000,
        recommendedMemoryGB: 8,
        isRecommended: false
    )

    /// 推荐平衡：Qwen3 1.7B 4-bit 量化版。
    public static let qwen3_1_7B = EmbeddedModelDescriptor(
        id: "mlx-community/Qwen3-1.7B-4bit",
        displayName: "Qwen3 1.7B（推荐平衡）",
        summary: "速度与语义理解兼顾，适合日常聊天、文档与终端截图打码。",
        estimatedSizeBytes: 1_100_000_000,
        recommendedMemoryGB: 8,
        isRecommended: true
    )

    /// 高精度：Qwen3 4B 4-bit 量化版。
    public static let qwen3_4B = EmbeddedModelDescriptor(
        id: "mlx-community/Qwen3-4B-4bit",
        displayName: "Qwen3 4B（高精度）",
        summary: "更强上下文与复杂指令遵循能力，适合复杂财务、合同与自定义 Prompt 场景。",
        estimatedSizeBytes: 2_400_000_000,
        recommendedMemoryGB: 16,
        isRecommended: false
    )

    /// 全部内置精选模型列表。
    public static let all: [EmbeddedModelDescriptor] = [
        qwen3_0_6B,
        qwen3_1_7B,
        qwen3_4B,
    ]

    /// 按仓库 ID 查找模型描述符。
    public static func descriptor(for modelID: String) -> EmbeddedModelDescriptor? {
        all.first { $0.id == modelID }
    }

    /// 将 Hugging Face 仓库 ID 转为安全的单级目录名（如 `mlx-community__Qwen3-1.7B-4bit`）。
    public static func sanitizedDirectoryName(for modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = trimmed.replacingOccurrences(of: "/", with: "__")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let sanitized = replaced.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(sanitized)
        return result.isEmpty ? "unknown-model" : result
    }

    /// 默认本地模型根目录：`~/Library/Application Support/Blink/Models/`。
    public static func defaultModelsRootURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Blink", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }
}
