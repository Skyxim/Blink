import AppKit
import BlinkCanvas
import BlinkCapture
import BlinkCore
import BlinkRedaction
import BlinkUI

/// 单次截图会话状态机协调器：权限检查 → 多屏并行定格 → 遮罩吸附与标注 → 导出/贴图/移交辅助窗口。
@MainActor
final class CaptureSession {
    enum State: Equatable {
        case idle
        case checkingPermission
        case onboarding
        case freezing
        case selecting
        case adjusting
        case annotating
        case finishing
        case assistant
    }

    private let permissionChecker: PermissionChecking
    private let screenCapturer: ScreenCapturing
    private let axHitTester: any ElementHitTesting
    private let redactionPipeline: any RedactionPipeline
    private let renderer: DocumentRenderer
    private let exporter: DocumentExporter
    private let settingsStore: UserDefaultsSettingsStore
    private let presetStore: PromptPresetStore

    private let onRequirePermission: () -> Void
    private let onRecordLastDocument: (CaptureDocument) -> Void
    private let onOpenPin: (CaptureDocument) -> Void
    private let onOpenAssistant: (AssistantHandoffPayload) -> Void

    private(set) var state: State = .idle
    private var freezeTask: Task<Void, Never>?
    private var activeOverlay: OverlayController?

    init(
        permissionChecker: PermissionChecking,
        screenCapturer: ScreenCapturing,
        axHitTester: any ElementHitTesting,
        redactionPipeline: any RedactionPipeline,
        renderer: DocumentRenderer,
        exporter: DocumentExporter,
        settingsStore: UserDefaultsSettingsStore,
        presetStore: PromptPresetStore,
        onRequirePermission: @escaping () -> Void,
        onRecordLastDocument: @escaping (CaptureDocument) -> Void,
        onOpenPin: @escaping (CaptureDocument) -> Void,
        onOpenAssistant: @escaping (AssistantHandoffPayload) -> Void
    ) {
        self.permissionChecker = permissionChecker
        self.screenCapturer = screenCapturer
        self.axHitTester = axHitTester
        self.redactionPipeline = redactionPipeline
        self.renderer = renderer
        self.exporter = exporter
        self.settingsStore = settingsStore
        self.presetStore = presetStore
        self.onRequirePermission = onRequirePermission
        self.onRecordLastDocument = onRecordLastDocument
        self.onOpenPin = onOpenPin
        self.onOpenAssistant = onOpenAssistant
    }

    /// 触发一次截屏会话；若当前已有活动会话，先取消再重新开始。
    func triggerCapture(mode: CaptureMode = .standard) {
        if state != .idle {
            BlinkLog.capture.info("restarting active capture session")
            cancel()
        }

        state = .checkingPermission
        if permissionChecker.screenCaptureStatus() != .authorized {
            BlinkLog.capture.notice("screen capture permission denied, presenting onboarding")
            state = .onboarding
            onRequirePermission()
            state = .idle
            return
        }

        state = .freezing
        let showsCursor = settingsStore.settings.showsCursorInCapture
        let capturer = screenCapturer

        freezeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let frames = try await capturer.captureAllDisplays(showsCursor: showsCursor)
                try Task.checkCancellation()
                guard !frames.isEmpty else {
                    BlinkLog.capture.error("capture returned empty frame list")
                    self.state = .idle
                    return
                }
                BlinkLog.capture.info("captured \(frames.count) display(s), entering overlay mode=\(mode.rawValue)")
                self.presentOverlay(with: frames, mode: mode)
            } catch is CancellationError {
                BlinkLog.capture.debug("capture freeze task cancelled")
                self.state = .idle
            } catch {
                BlinkLog.capture.error("capture session failed: \(error.localizedDescription)")
                self.state = .idle
                self.presentCaptureFailureAlert(error)
            }
        }
    }

    /// 免框选直接截取当前鼠标所在屏幕并复制到剪贴板。
    func triggerFullscreenCopy() {
        if state != .idle {
            BlinkLog.capture.info("cancelling active capture session for fullscreen copy")
            cancel()
        }

        state = .checkingPermission
        if permissionChecker.screenCaptureStatus() != .authorized {
            BlinkLog.capture.notice("screen capture permission denied, presenting onboarding")
            state = .onboarding
            onRequirePermission()
            state = .idle
            return
        }

        state = .freezing
        let showsCursor = settingsStore.settings.showsCursorInCapture
        let capturer = screenCapturer
        let mouseLocation = NSEvent.mouseLocation

        freezeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let frames = try await capturer.captureAllDisplays(showsCursor: showsCursor)
                try Task.checkCancellation()
                guard let targetFrame = frames.first(where: { $0.geometry.appKitFrame.rect.contains(mouseLocation) }) ?? frames.first else {
                    BlinkLog.capture.error("fullscreen capture returned empty frame list")
                    self.state = .idle
                    return
                }

                let document = CaptureDocument(frame: targetFrame)
                try self.exporter.copyToPasteboard(document: document)
                self.onRecordLastDocument(document)
                self.state = .idle

                let size = targetFrame.fullPixelRect.rect.size
                TransientStatusHUD.shared.show(
                    "已复制当前屏幕截图（\(Int(size.width.rounded())) × \(Int(size.height.rounded()))）",
                    tone: .success,
                    onScreenFrame: targetFrame.geometry.appKitFrame.rect
                )
                BlinkLog.capture.info("fullscreen capture copied to pasteboard")
            } catch is CancellationError {
                BlinkLog.capture.debug("fullscreen capture task cancelled")
                self.state = .idle
            } catch {
                BlinkLog.capture.error("fullscreen capture failed: \(error.localizedDescription)")
                self.state = .idle
                TransientStatusHUD.shared.show(
                    "全屏截图失败：\(error.localizedDescription)",
                    tone: .warning,
                    duration: 2.8
                )
            }
        }
    }

    /// 屏幕配置变化时自动取消活动会话。
    func handleScreenParametersChanged() {
        if state != .idle {
            BlinkLog.capture.notice("display parameters changed during active session, cancelling")
            cancel()
        }
    }

    /// 立即取消当前会话并释放遮罩资源。
    func cancel() {
        freezeTask?.cancel()
        freezeTask = nil
        activeOverlay?.dismiss()
        activeOverlay = nil
        state = .idle
    }

    // MARK: - 遮罩编排

    private func presentOverlay(with frames: [CapturedFrame], mode: CaptureMode) {
        let overlay = OverlayController(
            frames: frames,
            mode: mode,
            axHitTester: axHitTester,
            redactionPipeline: redactionPipeline,
            renderer: renderer,
            exporter: exporter,
            settingsStore: settingsStore,
            presetStore: presetStore
        )

        overlay.onPhaseChanged = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .selecting: self.state = .selecting
            case .adjusting: self.state = .adjusting
            case .annotating: self.state = .annotating
            }
        }

        overlay.onCopyCompleted = { [weak self] document in
            guard let self else { return }
            self.state = .finishing
            self.activeOverlay = nil
            self.onRecordLastDocument(document)
            self.state = .idle
            BlinkLog.capture.info("capture session finished via copy")
        }

        overlay.onSaveCompleted = { [weak self] document, url in
            guard let self else { return }
            self.state = .finishing
            self.activeOverlay = nil
            self.onRecordLastDocument(document)
            self.state = .idle
            BlinkLog.capture.info("capture session finished via save (\(url?.lastPathComponent ?? "none"))")
        }

        overlay.onPinRequested = { [weak self] document in
            guard let self else { return }
            self.state = .finishing
            self.activeOverlay = nil
            self.onRecordLastDocument(document)
            self.onOpenPin(document)
            self.state = .idle
            BlinkLog.capture.info("capture session handed off to pin window")
        }

        overlay.onOpenAssistantRequested = { [weak self] payload in
            guard let self else { return }
            self.state = .assistant
            self.activeOverlay = nil
            self.onRecordLastDocument(payload.document)
            self.onOpenAssistant(payload)
            self.state = .idle
            BlinkLog.capture.info("capture session handed off to assistant window")
        }

        overlay.onDirectOCRCompleted = { [weak self] text, screenFrame in
            guard let self else { return }
            self.state = .finishing
            self.activeOverlay = nil
            self.state = .idle
            let charCount = text.trimmingCharacters(in: .whitespacesAndNewlines).count
            TransientStatusHUD.shared.show(
                "已复制识别文字（\(charCount) 字）",
                tone: .success,
                onScreenFrame: screenFrame
            )
            BlinkLog.capture.info("capture session finished via direct ocr (\(charCount) chars)")
        }

        overlay.onDirectQuickSaveCompleted = { [weak self] document, outcome, screenFrame in
            guard let self else { return }
            self.state = .finishing
            self.activeOverlay = nil
            self.onRecordLastDocument(document)
            self.state = .idle
            switch outcome {
            case let .saved(url):
                TransientStatusHUD.shared.show(
                    "已保存 \(url.lastPathComponent)",
                    tone: .success,
                    onScreenFrame: screenFrame
                )
            case let .fallbackToPasteboard(reason):
                TransientStatusHUD.shared.show(
                    reason,
                    tone: .warning,
                    onScreenFrame: screenFrame,
                    duration: 2.8
                )
            case .cancelled, .failed:
                break
            }
            BlinkLog.capture.info("capture session finished via direct quick save")
        }

        overlay.onCancelled = { [weak self] in
            guard let self else { return }
            self.activeOverlay = nil
            self.state = .idle
            BlinkLog.capture.debug("capture overlay cancelled by user")
        }

        activeOverlay = overlay
        state = .selecting
        overlay.present()
    }

    private func presentCaptureFailureAlert(_ error: Error) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "截屏失败"
        alert.informativeText = "无法捕获屏幕画面，请检查屏幕录制权限或稍后重试。\n\(error.localizedDescription)"
        alert.alertStyle = .warning
        alert.runModal()
    }
}
