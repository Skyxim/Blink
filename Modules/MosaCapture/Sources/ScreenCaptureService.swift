import CoreGraphics
import Foundation
import MosaCore
import ScreenCaptureKit

/// 屏幕捕获错误。
public enum ScreenCaptureError: Error, Sendable {
    case mainDisplayNotFound
    case noDisplayAvailable
}

/// 仅由单个子任务独占消费的只读截屏任务载荷（filter 与 configuration 创建后不再修改）。
private struct DisplayCaptureJob: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let filter: SCContentFilter
    let configuration: SCStreamConfiguration
    let geometry: DisplayGeometry
    let windows: [WindowSnapshot]
}

/// 基于 ScreenCaptureKit 的多屏/主屏定格服务。
public actor ScreenCaptureService: ScreenCapturing {
    private let excludedBundleID: String?

    public init(excludedBundleID: String? = Bundle.main.bundleIdentifier) {
        self.excludedBundleID = excludedBundleID
    }

    public func captureMainDisplay() async throws -> CapturedFrame {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw ScreenCaptureError.mainDisplayNotFound
        }
        let job = makeJob(
            display: display,
            excluding: excludedApplications(from: content),
            primaryDisplayHeight: CGDisplayBounds(mainID).height,
            allWindows: snapshotOnScreenWindows()
        )
        return try await Self.execute(job)
    }

    public func captureAllDisplays() async throws -> [CapturedFrame] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        let excludedApps = excludedApplications(from: content)
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let allWindows = snapshotOnScreenWindows()
        let jobs = content.displays.map { display in
            makeJob(
                display: display,
                excluding: excludedApps,
                primaryDisplayHeight: primaryHeight,
                allWindows: allWindows
            )
        }

        return try await withThrowingTaskGroup(of: CapturedFrame?.self) { group in
            for job in jobs {
                group.addTask {
                    do {
                        return try await Self.execute(job)
                    } catch {
                        MosaLog.capture.error("failed to capture display \(job.displayID): \(error.localizedDescription)")
                        return nil
                    }
                }
            }

            var frames: [CapturedFrame] = []
            for try await frame in group {
                if let frame {
                    frames.append(frame)
                }
            }
            guard !frames.isEmpty else {
                throw ScreenCaptureError.noDisplayAvailable
            }
            return frames
        }
    }

    private func excludedApplications(from content: SCShareableContent) -> [SCRunningApplication] {
        guard let excludedBundleID else { return [] }
        return content.applications.filter { $0.bundleIdentifier == excludedBundleID }
    }

    private func makeJob(
        display: SCDisplay,
        excluding apps: [SCRunningApplication],
        primaryDisplayHeight: CGFloat,
        allWindows: [WindowSnapshot]
    ) -> DisplayCaptureJob {
        let scale = backingScaleFactor(for: display.displayID)
        let filter = SCContentFilter(
            display: display,
            excludingApplications: apps,
            exceptingWindows: []
        )
        let configuration = SCStreamConfiguration()
        configuration.width = Int(CGFloat(display.width) * scale)
        configuration.height = Int(CGFloat(display.height) * scale)
        configuration.showsCursor = false

        let bounds = CGDisplayBounds(display.displayID)
        let geometry = DisplayGeometry(
            displayID: display.displayID,
            globalFrame: GlobalScreenRect(bounds),
            primaryDisplayHeight: primaryDisplayHeight,
            backingScaleFactor: scale
        )
        let displayWindows = allWindows.filter { $0.frame.rect.intersects(bounds) }
        return DisplayCaptureJob(
            displayID: display.displayID,
            filter: filter,
            configuration: configuration,
            geometry: geometry,
            windows: displayWindows
        )
    }

    private static func execute(_ job: DisplayCaptureJob) async throws -> CapturedFrame {
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: job.filter,
            configuration: job.configuration
        )
        return CapturedFrame(
            displayID: job.displayID,
            image: image,
            geometry: job.geometry,
            windows: job.windows
        )
    }

    private func backingScaleFactor(for displayID: CGDirectDisplayID) -> CGFloat {
        guard let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 else {
            return 1.0
        }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    private func snapshotOnScreenWindows() -> [WindowSnapshot] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier

        return infoList.compactMap { entry in
            guard
                let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 24, rect.height >= 24
            else {
                return nil
            }
            let title = entry[kCGWindowName as String] as? String
            return WindowSnapshot(
                windowID: windowID,
                pid: pid,
                frame: GlobalScreenRect(rect),
                title: title
            )
        }
    }
}
