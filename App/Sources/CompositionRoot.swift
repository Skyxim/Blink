import AppKit
import BlinkCanvas
import BlinkCapture
import BlinkCore
import BlinkRedaction
import BlinkRedactionMLX
import BlinkUI

/// 应用级依赖装配根（Composition Root）：统一管理核心服务、存储、多后端 AI 语义路由器与多窗口集合生命周期。
@MainActor
final class CompositionRoot {
    let settingsStore: UserDefaultsSettingsStore
    let presetStore: PromptPresetStore
    let secretStore: KeychainSecretStore
    let permissionChecker: PermissionChecking
    let screenCaptureService: ScreenCaptureService
    let axHitTester: AXHitTester
    let hotKeyCenter: HotKeyCenter
    let renderer: DocumentRenderer
    let exporter: DocumentExporter
    let embeddedModelManager: MLXModelManager
    let semanticEngineRouter: SemanticEngineRouter
    let redactionPipeline: DefaultRedactionPipeline

    /// 内存保留最近一次截图文档，供菜单栏「贴图上次截图」与「辅助窗口打开上次截图」使用。
    private(set) var lastDocument: CaptureDocument?

    /// 多窗口集合（贴图窗口与辅助窗口均支持同时打开多个）。
    private var pinWindows: [PinWindowController] = []
    private var assistantWindows: [AssistantWindowController] = []

    lazy var onboardingWindowController = PermissionOnboardingWindowController(
        permissionChecker: permissionChecker
    )

    lazy var settingsWindowController = SettingsWindowController(
        settingsStore: settingsStore,
        presetStore: presetStore,
        hotKeyRegister: hotKeyCenter,
        permissionChecker: permissionChecker,
        semanticRouter: semanticEngineRouter,
        embeddedModelManager: embeddedModelManager,
        secretStore: secretStore,
        onRebindHotKey: { [weak self] action, descriptor in
            self?.rebindHotKey(action: action, to: descriptor)
        }
    )

    lazy var captureSession = CaptureSession(
        permissionChecker: permissionChecker,
        screenCapturer: screenCaptureService,
        axHitTester: axHitTester,
        redactionPipeline: redactionPipeline,
        renderer: renderer,
        exporter: exporter,
        settingsStore: settingsStore,
        presetStore: presetStore,
        onRequirePermission: { [weak self] in
            self?.onboardingWindowController.present()
        },
        onRecordLastDocument: { [weak self] document in
            self?.recordLastDocument(document)
        },
        onOpenPin: { [weak self] document in
            self?.openPin(document: document)
        },
        onOpenAssistant: { [weak self] payload in
            self?.openAssistant(payload: payload)
        }
    )

    init() {
        let settings = UserDefaultsSettingsStore()
        let secrets = KeychainSecretStore()

        settingsStore = settings
        presetStore = PromptPresetStore()
        secretStore = secrets
        permissionChecker = PermissionService()
        screenCaptureService = ScreenCaptureService()
        axHitTester = AXHitTester()
        hotKeyCenter = HotKeyCenter()
        renderer = DocumentRenderer()
        exporter = DocumentExporter(renderer: renderer)

        let modelManager = MLXModelManager(
            idleUnloadMinutesProvider: {
                await MainActor.run { settings.settings.embeddedModel.idleUnloadMinutes }
            }
        )
        let mlxEngine = MLXTextEngine(
            modelManager: modelManager,
            configProvider: {
                await MainActor.run { settings.settings.embeddedModel }
            }
        )
        let openAIEngine = OpenAICompatibleEngine(
            configProvider: {
                await MainActor.run { settings.settings.openAICompatible }
            },
            secretStore: secrets
        )
        let openAIDecisionsEngine = OpenAIDecisionsEngine(
            configProvider: {
                await MainActor.run { settings.settings.decisionsAPI }
            },
            secretStore: secrets
        )
        let geminiDecisionsEngine = GeminiDecisionsEngine(
            configProvider: {
                await MainActor.run { settings.settings.decisionsAPI }
            },
            secretStore: secrets
        )
        let router = SemanticEngineRouter(
            foundationModelsEngine: FoundationModelsEngine(),
            embeddedMLXEngine: mlxEngine,
            openAICompatibleEngine: openAIEngine,
            settingsProvider: {
                await MainActor.run { settings.settings }
            },
            secretStore: secrets,
            openAIDecisionsEngine: openAIDecisionsEngine,
            geminiDecisionsEngine: geminiDecisionsEngine
        )

        embeddedModelManager = modelManager
        semanticEngineRouter = router
        redactionPipeline = DefaultRedactionPipeline(semanticEngine: router)
    }

    // MARK: - 文档记忆与快捷键重绑

    func recordLastDocument(_ document: CaptureDocument) {
        lastDocument = document
    }

    /// 尝试重绑全局快捷键并在成功时持久化至设置存储。
    func rebindHotKey(action: HotKeyAction, to descriptor: HotKeyDescriptor) -> (any Error)? {
        do {
            try hotKeyCenter.rebind(action: action, to: descriptor)
            settingsStore.update { settings in
                switch action {
                case .capture:
                    settings.captureHotKey = descriptor
                case .pinClipboard:
                    settings.pinHotKey = descriptor
                }
            }
            BlinkLog.app.info("rebound hotkey \(action.rawValue) to \(descriptor.displayString)")
            return nil
        } catch {
            BlinkLog.app.error("failed to rebind hotkey \(action.rawValue): \(error.localizedDescription)")
            return error
        }
    }

    // MARK: - 多窗口管理（贴图窗口与辅助窗口）

    /// 打开基于共享 `CaptureDocument` 的浮动贴图窗口。
    func openPin(document: CaptureDocument) {
        recordLastDocument(document)
        let controller = PinWindowController(
            document: document,
            renderer: renderer,
            exporter: exporter,
            settingsStore: settingsStore
        )
        attachPinCallbacks(controller)
        pinWindows.append(controller)
        controller.present()
    }

    /// 从系统剪贴板创建贴图窗口（对应 F3 全局快捷键）。
    func openPinFromClipboard() {
        guard let image = BlinkExportHelper.readPasteboardImage() else {
            BlinkLog.ui.info("no image available on pasteboard for pin action")
            NSSound.beep()
            return
        }
        let controller = PinWindowController(
            image: image,
            renderer: renderer,
            exporter: exporter,
            settingsStore: settingsStore
        )
        attachPinCallbacks(controller)
        pinWindows.append(controller)
        controller.present()
    }

    /// 贴图最近一次截图。
    func openPinLastDocument() {
        guard let lastDocument else {
            NSSound.beep()
            return
        }
        openPin(document: lastDocument)
    }

    /// 以同一 `CaptureDocument`（及可选 OCR / 打码建议上下文）打开辅助编辑窗口。
    func openAssistant(payload: AssistantHandoffPayload) {
        recordLastDocument(payload.document)
        if let existing = assistantWindows.first(where: { $0.captureDocument === payload.document }) {
            existing.present()
            return
        }

        let controller = AssistantWindowController(
            document: payload.document,
            pipeline: redactionPipeline,
            renderer: renderer,
            exporter: exporter,
            settingsStore: settingsStore,
            presetStore: presetStore,
            semanticRouter: semanticEngineRouter,
            initialOCR: payload.ocrResult,
            initialSuggestions: payload.suggestions,
            initialPresetID: payload.selectedPresetID,
            initialDirective: payload.customDirective
        )
        controller.onPinRequested = { [weak self] doc in
            self?.openPin(document: doc)
        }
        controller.onClose = { [weak self, weak controller] closed in
            guard let self else { return }
            self.assistantWindows.removeAll { $0 === closed }
            let docID = closed.captureDocument.id
            Task { await self.redactionPipeline.clearCache(for: docID) }
            _ = controller
        }
        assistantWindows.append(controller)
        controller.present()
    }

    /// 在辅助窗口中打开最近一次截图。
    func openAssistantLastDocument() {
        guard let lastDocument else {
            NSSound.beep()
            return
        }
        openAssistant(payload: AssistantHandoffPayload(document: lastDocument))
    }

    private func attachPinCallbacks(_ controller: PinWindowController) {
        controller.onEditInAssistant = { [weak self] doc in
            self?.openAssistant(payload: AssistantHandoffPayload(document: doc))
        }
        controller.onClose = { [weak self] closed in
            self?.pinWindows.removeAll { $0 === closed }
        }
    }
}
