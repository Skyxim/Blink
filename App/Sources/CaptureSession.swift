import MosaCanvas
import MosaCore

/// 单次截图会话协调器（Phase 0：权限检查 → 主屏定格写入剪贴板；Phase 1 接入遮罩与选区状态机）。
final class CaptureSession {
    enum State: Equatable {
        case idle
        case capturing
    }

    private let permissionChecker: PermissionChecking
    private let screenCapturer: ScreenCapturing
    private let exporter: DocumentExporter
    private let onRequirePermission: () -> Void

    private(set) var state: State = .idle
    private var activeTask: Task<Void, Never>?

    init(
        permissionChecker: PermissionChecking,
        screenCapturer: ScreenCapturing,
        exporter: DocumentExporter,
        onRequirePermission: @escaping () -> Void
    ) {
        self.permissionChecker = permissionChecker
        self.screenCapturer = screenCapturer
        self.exporter = exporter
        self.onRequirePermission = onRequirePermission
    }

    func triggerCapture() {
        if permissionChecker.screenCaptureStatus() != .authorized {
            MosaLog.capture.notice("screen capture permission denied, presenting onboarding")
            onRequirePermission()
            return
        }

        activeTask?.cancel()
        state = .capturing
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.state = .idle }
            do {
                let frame = try await screenCapturer.captureMainDisplay()
                try Task.checkCancellation()
                let document = CaptureDocument(frame: frame)
                try exporter.copyToPasteboard(document: document)
                MosaLog.capture.info("captured main display (\(frame.image.width)x\(frame.image.height)) to pasteboard")
            } catch is CancellationError {
                MosaLog.capture.debug("capture session cancelled")
            } catch {
                MosaLog.capture.error("capture session failed: \(error.localizedDescription)")
            }
        }
    }

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        state = .idle
    }
}
