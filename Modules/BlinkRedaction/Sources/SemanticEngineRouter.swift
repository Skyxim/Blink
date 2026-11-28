import Foundation
import BlinkCore
import OSLog

/// 语义打码引擎解析结果，携带命中的具体后端引擎实例或其精确降级原因。
public enum SemanticEngineResolution: Sendable {
    case resolved(any ReportingSemanticRedactionEngine)
    case unavailable(DegradeReason)
}

/// 统一节点决策引擎解析结果，携带命中的 `SemanticDecisionEngine` 或降级原因。
public enum SemanticDecisionEngineResolution: Sendable {
    case resolved(any SemanticDecisionEngine)
    case unavailable(DegradeReason)
}

/// 多后端语义打码与节点决策统一路由器：
/// 按用户 `AIEnginePreference` 动态选择 Apple Foundation Models、内嵌 MLX 模型、OpenAI 兼容 API
/// 或显式启用的可选云端 Decisions API（OpenAI `/v1/decisions` / Gemini `gemini-decision-1`）。
///
/// 隐私铁律：在 `.auto` 模式下**绝不自动把用户截图发往云端 Decisions API**，仅走本机优先链；
/// 云端 Decisions API 仅在用户显式选择 `.decisionsAPI` 时触发。
public final class SemanticEngineRouter: ReportingSemanticRedactionEngine, SemanticDecisionEngine, Sendable {
    public let id: EngineID = .router
    public let requiresSoMImage: Bool = false

    public let foundationModelsEngine: any ReportingSemanticRedactionEngine
    public let embeddedMLXEngine: (any ReportingSemanticRedactionEngine)?
    public let openAICompatibleEngine: any ReportingSemanticRedactionEngine
    public let openAIDecisionsEngine: (any SemanticDecisionEngine)?
    public let geminiDecisionsEngine: (any SemanticDecisionEngine)?
    private let settingsProvider: @Sendable () async -> AppSettings

    public init(
        foundationModelsEngine: any ReportingSemanticRedactionEngine = FoundationModelsEngine(),
        embeddedMLXEngine: (any ReportingSemanticRedactionEngine)? = nil,
        openAICompatibleEngine: (any ReportingSemanticRedactionEngine)? = nil,
        settingsProvider: @escaping @Sendable () async -> AppSettings = { .default },
        secretStore: any SecretStoring = KeychainSecretStore(),
        openAIDecisionsEngine: (any SemanticDecisionEngine)? = nil,
        geminiDecisionsEngine: (any SemanticDecisionEngine)? = nil
    ) {
        self.foundationModelsEngine = foundationModelsEngine
        self.embeddedMLXEngine = embeddedMLXEngine
        self.settingsProvider = settingsProvider
        self.openAICompatibleEngine = openAICompatibleEngine ?? OpenAICompatibleEngine(
            configProvider: { await settingsProvider().openAICompatible },
            secretStore: secretStore
        )
        self.openAIDecisionsEngine = openAIDecisionsEngine ?? OpenAIDecisionsEngine(
            configProvider: { await settingsProvider().decisionsAPI },
            secretStore: secretStore
        )
        self.geminiDecisionsEngine = geminiDecisionsEngine ?? GeminiDecisionsEngine(
            configProvider: { await settingsProvider().decisionsAPI },
            secretStore: secretStore
        )
    }

    /// 结合当前全局设置与本次请求覆盖参数，解析最终执行的兼容语义引擎实例。
    public func resolveEngine(for input: SemanticInput? = nil) async -> SemanticEngineResolution {
        let settings = await settingsProvider()
        let preference = input?.enginePreference ?? settings.aiEnginePreference
        let openAIConfig = input?.openAIConfig ?? settings.openAICompatible

        switch preference {
        case .auto:
            // 1. 优先 Apple Foundation Models
            let appleAvailability = await foundationModelsEngine.detailedAvailability()
            if case .available = appleAvailability {
                return .resolved(foundationModelsEngine)
            }

            // 2. 其次内嵌 MLX 离线模型（若已注册且已下载就绪）
            if let mlxEngine = embeddedMLXEngine {
                let mlxAvailability = await mlxEngine.detailedAvailability()
                if case .available = mlxAvailability {
                    return .resolved(mlxEngine)
                }
            }

            // 3. 再次 OpenAI 兼容端点（若已配置合法 baseURL 与 modelName 且可用）
            if openAIConfig.isConfigured {
                let openAIAvailability = await checkOpenAIAvailability(overrideConfig: openAIConfig)
                if case .available = openAIAvailability {
                    return .resolved(openAICompatibleEngine)
                }
            }

            // 严禁在 `.auto` 模式下自动回退至云端 Decisions API！
            if case let .unavailable(reason) = appleAvailability {
                return .unavailable(reason)
            }
            return .unavailable(.aiUnavailable(message: "未找到可用的 AI 语义引擎，已仅执行快速通道打码；可在设置 → AI 与预设中下载内嵌模型或配置 OpenAI 兼容端点"))

        case .appleIntelligence:
            let availability = await foundationModelsEngine.detailedAvailability()
            switch availability {
            case .available:
                return .resolved(foundationModelsEngine)
            case let .unavailable(reason):
                return .unavailable(reason)
            }

        case .embeddedMLX:
            guard let mlxEngine = embeddedMLXEngine else {
                return .unavailable(.aiUnavailable(message: "当前版本未启用内嵌离线模型引擎，可切换至其他 AI 引擎"))
            }
            let availability = await mlxEngine.detailedAvailability()
            switch availability {
            case .available:
                return .resolved(mlxEngine)
            case let .unavailable(reason):
                return .unavailable(reason)
            }

        case .openAICompatible:
            let availability = await checkOpenAIAvailability(overrideConfig: openAIConfig)
            switch availability {
            case .available:
                return .resolved(openAICompatibleEngine)
            case let .unavailable(reason):
                return .unavailable(reason)
            }

        case .decisionsAPI:
            return .unavailable(.aiUnavailable(message: "云端决策 API 需通过结构化节点决策管线调用"))
        }
    }

    /// 结合全局设置与本次请求覆盖参数，解析最终执行的 `SemanticDecisionEngine`。
    /// 严守隐私红线：`.auto` 模式下绝不路由至云端 Decisions API，仅在显式 `.decisionsAPI` 时启用。
    public func resolveDecisionEngine(for input: SemanticDecisionInput? = nil) async -> SemanticDecisionEngineResolution {
        let settings = await settingsProvider()
        let preference = input?.enginePreference ?? settings.aiEnginePreference
        let openAIConfig = input?.openAIConfig ?? settings.openAICompatible
        let decisionsConfig = input?.decisionsAPIConfig ?? settings.decisionsAPI

        switch preference {
        case .auto:
            // 1. Apple Foundation Models
            if let appleDecision = foundationModelsEngine as? any SemanticDecisionEngine {
                let status = await appleDecision.detailedAvailability()
                if case .available = status {
                    return .resolved(appleDecision)
                }
            }

            // 2. 内嵌 MLX（已升级实现 SemanticDecisionEngine 时直接命中）
            if let mlxDecision = embeddedMLXEngine as? any SemanticDecisionEngine {
                let status = await mlxDecision.detailedAvailability()
                if case .available = status {
                    return .resolved(mlxDecision)
                }
            }

            // 3. OpenAI 兼容端点（已配置时）
            if openAIConfig.isConfigured, let openAIDecision = openAICompatibleEngine as? any SemanticDecisionEngine {
                let status = await checkOpenAIAvailability(overrideConfig: openAIConfig)
                if case .available = status {
                    return .resolved(openAIDecision)
                }
            }

            // 绝不在 `.auto` 下自动触发云端 Decisions API！
            let appleAvailability = await foundationModelsEngine.detailedAvailability()
            if case let .unavailable(reason) = appleAvailability {
                return .unavailable(reason)
            }
            return .unavailable(.aiUnavailable(message: "未找到可用的本地 AI 决策引擎，已仅执行快速通道打码"))

        case .appleIntelligence:
            guard let appleDecision = foundationModelsEngine as? any SemanticDecisionEngine else {
                return .unavailable(.aiUnavailable(message: "Apple Intelligence 决策引擎不可用"))
            }
            let status = await appleDecision.detailedAvailability()
            switch status {
            case .available: return .resolved(appleDecision)
            case let .unavailable(reason): return .unavailable(reason)
            }

        case .embeddedMLX:
            guard let mlxDecision = embeddedMLXEngine as? any SemanticDecisionEngine else {
                return .unavailable(.aiUnavailable(message: "当前内嵌离线模型尚未启用节点决策模式"))
            }
            let status = await mlxDecision.detailedAvailability()
            switch status {
            case .available: return .resolved(mlxDecision)
            case let .unavailable(reason): return .unavailable(reason)
            }

        case .openAICompatible:
            guard let openAIDecision = openAICompatibleEngine as? any SemanticDecisionEngine else {
                return .unavailable(.aiUnavailable(message: "OpenAI 兼容决策引擎不可用"))
            }
            let status = await checkOpenAIAvailability(overrideConfig: openAIConfig)
            switch status {
            case .available: return .resolved(openAIDecision)
            case let .unavailable(reason): return .unavailable(reason)
            }

        case .decisionsAPI:
            return await resolveExplicitDecisionsAPIEngine(config: decisionsConfig)
        }
    }

    /// 并行查询全部后端的当前可用性，供设置界面展示状态指示。
    public func allBackendAvailabilities() async -> [AIEnginePreference: DetailedEngineAvailability] {
        let settings = await settingsProvider()
        async let appleStatus = foundationModelsEngine.detailedAvailability()
        async let mlxStatus: DetailedEngineAvailability = {
            guard let mlx = embeddedMLXEngine else {
                return .unavailable(.aiUnavailable(message: "内嵌离线模型引擎未注册"))
            }
            return await mlx.detailedAvailability()
        }()
        async let openAIStatus = checkOpenAIAvailability(overrideConfig: settings.openAICompatible)
        async let decisionsStatus = checkDecisionsAPIAvailability(overrideConfig: settings.decisionsAPI)

        return [
            .appleIntelligence: await appleStatus,
            .embeddedMLX: await mlxStatus,
            .openAICompatible: await openAIStatus,
            .decisionsAPI: await decisionsStatus,
        ]
    }

    public func detailedAvailability() async -> DetailedEngineAvailability {
        let settings = await settingsProvider()
        if settings.aiEnginePreference == .decisionsAPI {
            return await checkDecisionsAPIAvailability(overrideConfig: settings.decisionsAPI)
        }
        switch await resolveEngine(for: nil) {
        case .resolved:
            return .available
        case let .unavailable(reason):
            return .unavailable(reason)
        }
    }

    public func availability() async -> EngineAvailability {
        await detailedAvailability().engineAvailability
    }

    public func prewarm() async {
        let settings = await settingsProvider()
        if settings.aiEnginePreference == .decisionsAPI {
            return
        }
        if case let .resolved(engine) = await resolveEngine(for: nil) {
            await engine.prewarm()
        }
    }

    public func decide(_ input: SemanticDecisionInput) -> AsyncThrowingStream<SemanticDecisionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let resolution = await self.resolveDecisionEngine(for: input)
                switch resolution {
                case let .unavailable(reason):
                    continuation.yield(.degraded(reason))
                    continuation.finish()
                case let .resolved(engine):
                    BlinkLog.redaction.info("semantic decision router selected backend: \(engine.id.rawValue)")
                    do {
                        for try await event in engine.decide(input) {
                            if Task.isCancelled { break }
                            continuation.yield(event)
                        }
                        continuation.finish()
                    } catch is CancellationError {
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func analyze(_ input: SemanticInput) -> AsyncThrowingStream<[SemanticFinding], Error> {
        let eventStream = analyzeWithEvents(input)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in eventStream {
                        if case let .findings(batch) = event, !batch.isEmpty {
                            continuation.yield(batch)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func analyzeWithEvents(_ input: SemanticInput) -> AsyncThrowingStream<SemanticEngineEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let resolution = await self.resolveEngine(for: input)
                switch resolution {
                case let .unavailable(reason):
                    continuation.yield(.degraded(reason))
                    continuation.finish()
                case let .resolved(engine):
                    BlinkLog.redaction.info("semantic engine router selected backend: \(engine.id.rawValue)")
                    do {
                        for try await event in engine.analyzeWithEvents(input) {
                            if Task.isCancelled { break }
                            continuation.yield(event)
                        }
                        continuation.finish()
                    } catch is CancellationError {
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func checkOpenAIAvailability(overrideConfig: OpenAICompatibleConfig) async -> DetailedEngineAvailability {
        if let openAI = openAICompatibleEngine as? OpenAICompatibleEngine {
            return await openAI.detailedAvailability(using: overrideConfig)
        }
        return await openAICompatibleEngine.detailedAvailability()
    }

    private func resolveExplicitDecisionsAPIEngine(config: DecisionsAPIConfig) async -> SemanticDecisionEngineResolution {
        let target: (any SemanticDecisionEngine)?
        switch config.provider {
        case .openAI:
            target = openAIDecisionsEngine
        case .gemini:
            target = geminiDecisionsEngine
        }

        guard let engine = target else {
            return .unavailable(.aiUnavailable(message: "当前未注册对应的云端决策 API 引擎"))
        }
        let status = await checkDecisionsAPIAvailability(overrideConfig: config)
        switch status {
        case .available:
            return .resolved(engine)
        case let .unavailable(reason):
            return .unavailable(reason)
        }
    }

    private func checkDecisionsAPIAvailability(overrideConfig: DecisionsAPIConfig) async -> DetailedEngineAvailability {
        switch overrideConfig.provider {
        case .openAI:
            if let openAI = openAIDecisionsEngine as? OpenAIDecisionsEngine {
                return await openAI.detailedAvailability(using: overrideConfig)
            }
            guard let engine = openAIDecisionsEngine else {
                return .unavailable(.aiUnavailable(message: "OpenAI Decisions 引擎未注册"))
            }
            return await engine.detailedAvailability()

        case .gemini:
            if let gemini = geminiDecisionsEngine as? GeminiDecisionsEngine {
                return await gemini.detailedAvailability(using: overrideConfig)
            }
            guard let engine = geminiDecisionsEngine else {
                return .unavailable(.aiUnavailable(message: "Gemini Decisions 引擎未注册"))
            }
            return await engine.detailedAvailability()
        }
    }
}
