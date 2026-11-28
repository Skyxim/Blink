import Foundation
import Hub
import MLX
import MLXLLM
import MLXLMCommon
import BlinkCore
import BlinkRedaction
import OSLog

/// `BlinkRedactionMLX` 模型管理与加载错误。
public enum MLXModelManagerError: LocalizedError, Sendable {
    case invalidModelID(String)
    case modelNotInstalled(String)
    case incompleteDownload(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidModelID(modelID):
            return "无效的模型标识：\(modelID)"
        case let .modelNotInstalled(modelID):
            return "内嵌本地模型（\(modelID)）尚未下载"
        case let .incompleteDownload(modelID):
            return "模型（\(modelID)）下载不完整，缺少配置文件或权重文件"
        }
    }
}

/// 基于 Apple `mlx-swift-lm` 与 `HubApi` 的离线模型管理器：
/// - 负责将精选 4-bit 量化模型下载至 `~/Library/Application Support/Blink/Models/<sanitized-id>/`（支持镜像加速与取消/删除）；
/// - 维护实时下载进度与安装状态流；
/// - 缓存已加载的 `ModelContainer`，并在空闲达到配置时长（默认 5 分钟）后自动卸载释放统一内存。
public actor MLXModelManager: EmbeddedModelManaging {
    public nonisolated let availableModels: [EmbeddedModelDescriptor]

    private let modelsRootURL: URL
    private let idleUnloadMinutesProvider: @Sendable () async -> Int

    private var activeDownloads: [String: Task<Void, Error>] = [:]
    private var downloadStates: [String: EmbeddedModelStatus] = [:]
    private var subscribers: [String: [UUID: AsyncStream<EmbeddedModelStatus>.Continuation]] = [:]

    private var loadedModelID: String?
    private var loadedContainer: ModelContainer?
    private var idleUnloadTask: Task<Void, Never>?

    public init(
        modelsRootURL: URL = EmbeddedModelCatalog.defaultModelsRootURL(),
        availableModels: [EmbeddedModelDescriptor] = EmbeddedModelCatalog.all,
        idleUnloadMinutesProvider: @escaping @Sendable () async -> Int = { 5 }
    ) {
        self.modelsRootURL = modelsRootURL
        self.availableModels = availableModels
        self.idleUnloadMinutesProvider = idleUnloadMinutesProvider
    }

    // MARK: - EmbeddedModelManaging

    public func status(for modelID: String) async -> EmbeddedModelStatus {
        if let transient = downloadStates[modelID] {
            return transient
        }
        return diskStatus(for: modelID)
    }

    public nonisolated func statusStream(for modelID: String) -> AsyncStream<EmbeddedModelStatus> {
        AsyncStream { continuation in
            let token = UUID()
            Task {
                await self.registerSubscriber(token: token, modelID: modelID, continuation: continuation)
            }
            continuation.onTermination = { _ in
                Task {
                    await self.unregisterSubscriber(token: token, modelID: modelID)
                }
            }
        }
    }

    public func installedDirectory(for modelID: String) async -> URL? {
        let dir = modelDirectory(for: modelID)
        return Self.isValidModelDirectory(dir) ? dir : nil
    }

    public func download(modelID: String, mirrorBaseURL: String? = nil) async throws {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw MLXModelManagerError.invalidModelID(modelID)
        }

        if let existingTask = activeDownloads[trimmedID] {
            try await existingTask.value
            return
        }

        if let installedDir = await installedDirectory(for: trimmedID) {
            let size = Self.directorySizeBytes(installedDir)
            broadcast(status: .installed(sizeBytes: size), for: trimmedID)
            return
        }

        let sanitizedMirror = Self.normalizedMirrorEndpoint(mirrorBaseURL)
        let rootURL = modelsRootURL
        let targetDir = modelDirectory(for: trimmedID)
        let stagingBase = rootURL
            .appendingPathComponent(".staging", isDirectory: true)
            .appendingPathComponent("\(EmbeddedModelCatalog.sanitizedDirectoryName(for: trimmedID))-\(UUID().uuidString)", isDirectory: true)

        updateState(.downloading(progress: 0), for: trimmedID)

        let task = Task<Void, Error> { [weak self] in
            defer {
                try? FileManager.default.removeItem(at: stagingBase)
            }

            try FileManager.default.createDirectory(at: stagingBase, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

            let hub = HubApi(
                downloadBase: stagingBase,
                cache: nil,
                endpoint: sanitizedMirror,
                useBackgroundSession: false,
                useOfflineMode: false
            )
            let repo = Hub.Repo(id: trimmedID)
            let patterns = ["*.safetensors", "*.json", "*.jinja", "*.txt", "*.model"]

            let downloadedDir = try await hub.snapshot(
                from: repo,
                revision: "main",
                matching: patterns
            ) { progress in
                let fraction = min(max(progress.fractionCompleted, 0), 1)
                Task { [weak self] in
                    await self?.recordDownloadProgress(fraction, for: trimmedID)
                }
            }

            try Task.checkCancellation()

            guard Self.isValidModelDirectory(downloadedDir) else {
                throw MLXModelManagerError.incompleteDownload(trimmedID)
            }

            if FileManager.default.fileExists(atPath: targetDir.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: targetDir)
            }
            try FileManager.default.moveItem(at: downloadedDir, to: targetDir)
        }

        activeDownloads[trimmedID] = task

        do {
            try await task.value
            activeDownloads.removeValue(forKey: trimmedID)
            downloadStates.removeValue(forKey: trimmedID)
            let finalStatus = diskStatus(for: trimmedID)
            broadcast(status: finalStatus, for: trimmedID)
            BlinkLog.redaction.info("embedded mlx model downloaded: \(trimmedID)")
        } catch is CancellationError {
            activeDownloads.removeValue(forKey: trimmedID)
            downloadStates.removeValue(forKey: trimmedID)
            broadcast(status: diskStatus(for: trimmedID), for: trimmedID)
            BlinkLog.redaction.info("embedded mlx model download cancelled: \(trimmedID)")
            throw CancellationError()
        } catch {
            activeDownloads.removeValue(forKey: trimmedID)
            let failed = EmbeddedModelStatus.failed(message: error.localizedDescription)
            updateState(failed, for: trimmedID)
            BlinkLog.redaction.error("embedded mlx model download failed for \(trimmedID): \(error.localizedDescription)")
            throw error
        }
    }

    public func cancelDownload(modelID: String) async {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let task = activeDownloads.removeValue(forKey: trimmedID) {
            task.cancel()
        }
        downloadStates.removeValue(forKey: trimmedID)
        broadcast(status: diskStatus(for: trimmedID), for: trimmedID)
    }

    public func deleteModel(modelID: String) async throws {
        let trimmedID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        await cancelDownload(modelID: trimmedID)

        if loadedModelID == trimmedID {
            await unloadLoadedModel()
        }

        let dir = modelDirectory(for: trimmedID)
        if FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: dir)
        }
        downloadStates.removeValue(forKey: trimmedID)
        broadcast(status: .notInstalled, for: trimmedID)
        BlinkLog.redaction.info("embedded mlx model deleted: \(trimmedID)")
    }

    public func unloadLoadedModel() async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        if loadedContainer != nil {
            loadedContainer = nil
            loadedModelID = nil
            Memory.clearCache()
            BlinkLog.redaction.info("unloaded embedded mlx model weights from unified memory")
        }
    }

    // MARK: - 推理容器加载与空闲自动释放

    /// 从本地目录加载（或复用已缓存的）`ModelContainer`，严禁触发隐式网络下载。
    func loadContainer(for modelID: String) async throws -> ModelContainer {
        guard let directory = await installedDirectory(for: modelID) else {
            throw MLXModelManagerError.modelNotInstalled(modelID)
        }

        if loadedModelID == modelID, let existing = loadedContainer {
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            return existing
        }

        // 切换模型前先释放旧权重，避免多模型同时占用统一内存。
        if loadedContainer != nil {
            await unloadLoadedModel()
        }

        let offlineHub = HubApi(downloadBase: directory, cache: nil, useOfflineMode: true)
        let configuration = ModelConfiguration(directory: directory)
        let container = try await LLMModelFactory.shared.loadContainer(
            hub: offlineHub,
            configuration: configuration
        )
        loadedModelID = modelID
        loadedContainer = container
        BlinkLog.redaction.info("loaded embedded mlx model into memory: \(modelID)")
        return container
    }

    /// 推理结束后重新开启空闲自动卸载倒计时（默认 5 分钟）。
    func scheduleIdleUnload() async {
        idleUnloadTask?.cancel()
        let minutes = max(1, await idleUnloadMinutesProvider())
        let duration = Duration.seconds(minutes * 60)
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.unloadLoadedModel()
        }
    }

    /// 返回指定模型在本地的规范目录路径（用于测试或状态展示）。
    public nonisolated func modelDirectory(for modelID: String) -> URL {
        modelsRootURL.appendingPathComponent(
            EmbeddedModelCatalog.sanitizedDirectoryName(for: modelID),
            isDirectory: true
        )
    }

    // MARK: - 内部辅助

    private func recordDownloadProgress(_ fraction: Double, for modelID: String) {
        guard activeDownloads[modelID] != nil else { return }
        if case let .downloading(previous) = downloadStates[modelID],
           abs(previous - fraction) < 0.005, fraction < 1.0
        {
            return
        }
        updateState(.downloading(progress: fraction), for: modelID)
    }

    private func updateState(_ status: EmbeddedModelStatus, for modelID: String) {
        downloadStates[modelID] = status
        broadcast(status: status, for: modelID)
    }

    private func registerSubscriber(
        token: UUID,
        modelID: String,
        continuation: AsyncStream<EmbeddedModelStatus>.Continuation
    ) {
        subscribers[modelID, default: [:]][token] = continuation
        let current = downloadStates[modelID] ?? diskStatus(for: modelID)
        continuation.yield(current)
    }

    private func unregisterSubscriber(token: UUID, modelID: String) {
        subscribers[modelID]?.removeValue(forKey: token)
        if subscribers[modelID]?.isEmpty == true {
            subscribers.removeValue(forKey: modelID)
        }
    }

    private func broadcast(status: EmbeddedModelStatus, for modelID: String) {
        guard let continuations = subscribers[modelID]?.values else { return }
        for continuation in continuations {
            continuation.yield(status)
        }
    }

    private func diskStatus(for modelID: String) -> EmbeddedModelStatus {
        let dir = modelDirectory(for: modelID)
        guard Self.isValidModelDirectory(dir) else {
            return .notInstalled
        }
        return .installed(sizeBytes: Self.directorySizeBytes(dir))
    }

    static func normalizedMirrorEndpoint(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            return nil
        }
        return trimmed
    }

    static func isValidModelDirectory(_ directory: URL) -> Bool {
        let fm = FileManager.default
        let configPath = directory.appendingPathComponent("config.json", isDirectory: false).path(percentEncoded: false)
        guard fm.fileExists(atPath: configPath) else { return false }
        guard let entries = try? fm.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) else {
            return false
        }
        return entries.contains { $0.hasSuffix(".safetensors") }
    }

    static func directorySizeBytes(_ directory: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}
