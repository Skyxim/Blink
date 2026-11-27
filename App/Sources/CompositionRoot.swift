import AppKit
import MosaCanvas
import MosaCapture
import MosaCore
import MosaRedaction
import MosaUI

/// 应用级依赖装配根（Composition Root）。
final class CompositionRoot {
    let permissionChecker: PermissionChecking
    let screenCapturer: ScreenCapturing
    let hotKeyRegister: HotKeyRegistering
    let exporter: DocumentExporter
    let redactionPipeline: RedactionPipeline

    lazy var onboardingWindowController = PermissionOnboardingWindowController(
        permissionChecker: permissionChecker
    )
    lazy var settingsWindowController = SettingsWindowController(
        permissionChecker: permissionChecker
    )
    lazy var captureSession = CaptureSession(
        permissionChecker: permissionChecker,
        screenCapturer: screenCapturer,
        exporter: exporter,
        onRequirePermission: { [weak self] in
            self?.onboardingWindowController.present()
        }
    )

    init() {
        permissionChecker = PermissionService()
        screenCapturer = ScreenCaptureService()
        hotKeyRegister = HotKeyCenter()
        exporter = DocumentExporter()
        redactionPipeline = PlaceholderRedactionPipeline()
    }
}
