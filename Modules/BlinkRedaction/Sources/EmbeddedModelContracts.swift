import Foundation

/// 内嵌离线 MLX 模型描述符（轻量元数据，不依赖 MLX 运行时）。
public struct EmbeddedModelDescriptor: Sendable, Identifiable, Hashable, Codable {
    /// Hugging Face 仓库 ID（如 `mlx-community/Qwen3-1.7B-4bit`）。
    public let id: String
    /// 面向界面的简短展示名。
    public let displayName: String
    /// 适用场景与特点说明。
    public let summary: String
    /// 预估磁盘体积（字节）。
    public let estimatedSizeBytes: Int64
    /// 推荐统一内存容量（GB）。
    public let recommendedMemoryGB: Int
    /// 是否为默认推荐模型。
    public let isRecommended: Bool

    public init(
        id: String,
        displayName: String,
        summary: String,
        estimatedSizeBytes: Int64,
        recommendedMemoryGB: Int,
        isRecommended: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.summary = summary
        self.estimatedSizeBytes = estimatedSizeBytes
        self.recommendedMemoryGB = recommendedMemoryGB
        self.isRecommended = isRecommended
    }
}

/// 内嵌离线模型安装与下载状态。
public enum EmbeddedModelStatus: Sendable, Equatable {
    case notInstalled
    case downloading(progress: Double)
    case installed(sizeBytes: Int64)
    case failed(message: String)

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }
}

/// 内嵌离线模型管理协议（定义在 `BlinkRedaction`，由 `BlinkRedactionMLX` 实现，保持 `BlinkUI` 与 MLX 重型依赖彻底解耦）。
public protocol EmbeddedModelManaging: Sendable {
    /// 内置精选的离线模型目录。
    var availableModels: [EmbeddedModelDescriptor] { get }

    /// 查询指定模型当前安装/下载状态。
    func status(for modelID: String) async -> EmbeddedModelStatus

    /// 订阅指定模型的实时状态流（立即回放当前状态，并在下载进度或安装状态变更时持续推送）。
    func statusStream(for modelID: String) -> AsyncStream<EmbeddedModelStatus>

    /// 若模型已完整下载到本地，返回其本地目录 URL；否则返回 `nil`。
    func installedDirectory(for modelID: String) async -> URL?

    /// 启动或等待指定模型下载（支持传入 Hugging Face 镜像地址，如 `https://hf-mirror.com`）。
    func download(modelID: String, mirrorBaseURL: String?) async throws

    /// 取消进行中的模型下载任务。
    func cancelDownload(modelID: String) async

    /// 删除本地已下载模型并释放对应磁盘空间。
    func deleteModel(modelID: String) async throws

    /// 立即卸载常驻内存的模型权重以释放统一内存。
    func unloadLoadedModel() async
}
