import CoreGraphics
import CoreVideo
import Foundation
import BlinkCore
import ScreenCaptureKit

/// 屏幕捕获错误。
public enum ScreenCaptureError: Error, Sendable {
    case mainDisplayNotFound
    case noDisplayAvailable
    case missingScreenshotImage
}

/// 单块显示器的底层捕获模式：
/// - `directDisplayRect`：本应用在该屏无可见窗口时直接截取 WindowServer 实时合成画面，完整保留系统窗口阴影与 Liquid Glass 层次；
/// - `filteredExcludingWindows`：本应用在该屏有可见窗口时，仅剔除对应窗口并显式关闭阴影忽略开关。
private enum DisplayCaptureMode: @unchecked Sendable {
    case directDisplayRect(CGRect)
    case filteredExcludingWindows(SCContentFilter)
}

/// 仅由单个子任务独占消费的只读截屏任务载荷（配置与过滤器创建后不再修改）。
private struct DisplayCaptureJob: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let mode: DisplayCaptureMode
    let screenshotConfiguration: SCScreenshotConfiguration
    let fallbackFilter: SCContentFilter
    let fallbackStreamConfiguration: SCStreamConfiguration
    let geometry: DisplayGeometry
    let windows: [WindowSnapshot]
}

/// 基于 ScreenCaptureKit 的多屏/主屏定格服务，内置 SCShareableContent 缓存与自动失效机制。
public actor ScreenCaptureService: ScreenCapturing {
    private let excludedBundleID: String?
    private let cacheTTL: Duration
    private let clock = ContinuousClock()

    private var cachedContent: SCShareableContent?
    private var cacheUpdatedAt: ContinuousClock.Instant?
    private var cachedDisplayIDs: Set<CGDirectDisplayID> = []

    public init(
        excludedBundleID: String? = Bundle.main.bundleIdentifier,
        cacheTTL: Duration = .seconds(30)
    ) {
        self.excludedBundleID = excludedBundleID
        self.cacheTTL = cacheTTL
    }

    /// 预热并缓存可共享屏幕内容（建议在应用启动及屏幕参数变更后调用）。
    public func prewarm() async {
        do {
            _ = try await shareableContent(forceRefresh: true)
        } catch {
            BlinkLog.capture.debug("failed to prewarm shareable content: \(error.localizedDescription)")
        }
    }

    /// 主动失效 SCShareableContent 缓存（例如监听到屏幕参数变化通知时调用）。
    public func invalidateCache() {
        cachedContent = nil
        cacheUpdatedAt = nil
        cachedDisplayIDs = []
    }

    public func captureMainDisplay() async throws -> CapturedFrame {
        try await captureMainDisplay(showsCursor: false)
    }

    public func captureMainDisplay(showsCursor: Bool) async throws -> CapturedFrame {
        let (content, usedCache) = try await shareableContent(forceRefresh: false)
        do {
            return try await captureMainDisplay(using: content, showsCursor: showsCursor)
        } catch {
            guard usedCache else { throw error }
            BlinkLog.capture.info("retrying main display capture after invalidating stale shareable content cache")
            invalidateCache()
            let (freshContent, _) = try await shareableContent(forceRefresh: true)
            return try await captureMainDisplay(using: freshContent, showsCursor: showsCursor)
        }
    }

    public func captureAllDisplays() async throws -> [CapturedFrame] {
        try await captureAllDisplays(showsCursor: false)
    }

    public func captureAllDisplays(showsCursor: Bool) async throws -> [CapturedFrame] {
        let (content, usedCache) = try await shareableContent(forceRefresh: false)
        do {
            return try await captureAllDisplays(using: content, showsCursor: showsCursor)
        } catch {
            guard usedCache else { throw error }
            BlinkLog.capture.info("retrying all displays capture after invalidating stale shareable content cache")
            invalidateCache()
            let (freshContent, _) = try await shareableContent(forceRefresh: true)
            return try await captureAllDisplays(using: freshContent, showsCursor: showsCursor)
        }
    }

    // MARK: - 内部捕获实现

    private func captureMainDisplay(
        using initialContent: SCShareableContent,
        showsCursor: Bool
    ) async throws -> CapturedFrame {
        let windowScan = scanOnScreenWindows()
        let content = try await ensureContentCoversOwnWindows(
            initialContent: initialContent,
            ownWindowIDs: Set(windowScan.ownNormalWindows.map(\.windowID))
        )

        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw ScreenCaptureError.mainDisplayNotFound
        }
        let job = makeJob(
            display: display,
            content: content,
            ownNormalWindows: windowScan.ownNormalWindows,
            primaryDisplayHeight: CGDisplayBounds(mainID).height,
            allWindows: windowScan.otherWindows,
            showsCursor: showsCursor
        )
        return try await Self.execute(job)
    }

    private func captureAllDisplays(
        using initialContent: SCShareableContent,
        showsCursor: Bool
    ) async throws -> [CapturedFrame] {
        let windowScan = scanOnScreenWindows()
        let content = try await ensureContentCoversOwnWindows(
            initialContent: initialContent,
            ownWindowIDs: Set(windowScan.ownNormalWindows.map(\.windowID))
        )
        guard !content.displays.isEmpty else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let jobs = content.displays.map { display in
            makeJob(
                display: display,
                content: content,
                ownNormalWindows: windowScan.ownNormalWindows,
                primaryDisplayHeight: primaryHeight,
                allWindows: windowScan.otherWindows,
                showsCursor: showsCursor
            )
        }

        return try await withThrowingTaskGroup(of: CapturedFrame?.self) { group in
            for job in jobs {
                group.addTask {
                    do {
                        return try await Self.execute(job)
                    } catch {
                        BlinkLog.capture.error("failed to capture display \(job.displayID): \(error.localizedDescription)")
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

    /// 若本应用当前存在可见普通窗口且缓存的 `SCShareableContent` 尚未包含这些窗口，则强制刷新以确保窗口排除准确。
    private func ensureContentCoversOwnWindows(
        initialContent: SCShareableContent,
        ownWindowIDs: Set<CGWindowID>
    ) async throws -> SCShareableContent {
        guard !ownWindowIDs.isEmpty else { return initialContent }
        let cachedWindowIDs = Set(initialContent.windows.map(\.windowID))
        if ownWindowIDs.isSubset(of: cachedWindowIDs) {
            return initialContent
        }
        let (fresh, _) = try await shareableContent(forceRefresh: true)
        return fresh
    }

    private func shareableContent(forceRefresh: Bool) async throws -> (content: SCShareableContent, fromCache: Bool) {
        let currentDisplayIDs = activeDisplayIDs()

        if !forceRefresh,
           let cachedContent,
           let cacheUpdatedAt,
           cacheUpdatedAt.duration(to: clock.now) < cacheTTL,
           !cachedDisplayIDs.isEmpty,
           cachedDisplayIDs == currentDisplayIDs
        {
            return (cachedContent, true)
        }

        let fresh = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedContent = fresh
        cacheUpdatedAt = clock.now
        cachedDisplayIDs = Set(fresh.displays.map(\.displayID))
        return (fresh, false)
    }

    private func activeDisplayIDs() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displayIDs, &count) == .success else {
            return []
        }
        return Set(displayIDs.prefix(Int(count)))
    }

    private func makeJob(
        display: SCDisplay,
        content: SCShareableContent,
        ownNormalWindows: [WindowSnapshot],
        primaryDisplayHeight: CGFloat,
        allWindows: [WindowSnapshot],
        showsCursor: Bool
    ) -> DisplayCaptureJob {
        let scale = backingScaleFactor(for: display.displayID)
        let bounds = CGDisplayBounds(display.displayID)
        let pixelWidth = Int(CGFloat(display.width) * scale)
        let pixelHeight = Int(CGFloat(display.height) * scale)

        // 仅当本应用在该显示器上确实存在可见普通窗口（如设置窗或辅助工作台）时才走窗口过滤路径；
        // 常规无可见窗口场景直接截取显示器实时合成帧，避免 WindowServer 离屏重合成丢失系统窗口阴影与 Liquid Glass 层次。
        let ownWindowIDsOnDisplay = Set(
            ownNormalWindows
                .filter { $0.frame.rect.intersects(bounds) }
                .map(\.windowID)
        )
        let ownExcludedSCWindows: [SCWindow] = ownWindowIDsOnDisplay.isEmpty
            ? []
            : content.windows.filter { ownWindowIDsOnDisplay.contains($0.windowID) }

        let fallbackFilter = SCContentFilter(
            display: display,
            excludingWindows: ownExcludedSCWindows
        )

        let mode: DisplayCaptureMode = ownExcludedSCWindows.isEmpty
            ? .directDisplayRect(bounds)
            : .filteredExcludingWindows(fallbackFilter)

        let screenshotConfiguration = SCScreenshotConfiguration()
        screenshotConfiguration.width = pixelWidth
        screenshotConfiguration.height = pixelHeight
        screenshotConfiguration.showsCursor = showsCursor
        // macOS 26+ SCScreenshotConfiguration.ignoreShadows 默认为 true，必须显式关闭以保留系统窗口阴影与层次。
        screenshotConfiguration.ignoreShadows = false
        screenshotConfiguration.ignoreClipping = false
        screenshotConfiguration.includeChildWindows = true
        screenshotConfiguration.displayIntent = .local
        screenshotConfiguration.dynamicRange = .sdr

        let fallbackStreamConfiguration = SCStreamConfiguration()
        fallbackStreamConfiguration.width = pixelWidth
        fallbackStreamConfiguration.height = pixelHeight
        fallbackStreamConfiguration.showsCursor = showsCursor
        fallbackStreamConfiguration.pixelFormat = kCVPixelFormatType_32BGRA
        fallbackStreamConfiguration.captureResolution = .best
        fallbackStreamConfiguration.ignoreShadowsDisplay = false
        fallbackStreamConfiguration.ignoreShadowsSingleWindow = false
        fallbackStreamConfiguration.ignoreGlobalClipDisplay = false
        fallbackStreamConfiguration.ignoreGlobalClipSingleWindow = false
        fallbackStreamConfiguration.includeChildWindows = true
        fallbackStreamConfiguration.shouldBeOpaque = false
        fallbackStreamConfiguration.capturesShadowsOnly = false

        let geometry = DisplayGeometry(
            displayID: display.displayID,
            globalFrame: GlobalScreenRect(bounds),
            primaryDisplayHeight: primaryDisplayHeight,
            backingScaleFactor: scale
        )
        let displayWindows = allWindows.filter { $0.frame.rect.intersects(bounds) }
        return DisplayCaptureJob(
            displayID: display.displayID,
            mode: mode,
            screenshotConfiguration: screenshotConfiguration,
            fallbackFilter: fallbackFilter,
            fallbackStreamConfiguration: fallbackStreamConfiguration,
            geometry: geometry,
            windows: displayWindows
        )
    }

    private static func execute(_ job: DisplayCaptureJob) async throws -> CapturedFrame {
        let image: CGImage
        switch job.mode {
        case let .directDisplayRect(displayRect):
            let output = try await SCScreenshotManager.captureScreenshot(
                rect: displayRect,
                configuration: job.screenshotConfiguration
            )
            if let sdrImage = output.sdrImage {
                image = sdrImage
            } else {
                BlinkLog.capture.notice("direct screenshot returned nil sdrImage, falling back to captureImage")
                image = try await SCScreenshotManager.captureImage(
                    contentFilter: job.fallbackFilter,
                    configuration: job.fallbackStreamConfiguration
                )
            }

        case let .filteredExcludingWindows(filter):
            let output = try await SCScreenshotManager.captureScreenshot(
                contentFilter: filter,
                configuration: job.screenshotConfiguration
            )
            if let sdrImage = output.sdrImage {
                image = sdrImage
            } else {
                BlinkLog.capture.notice("filtered screenshot returned nil sdrImage, falling back to captureImage")
                image = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: job.fallbackStreamConfiguration
                )
            }
        }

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

    private struct WindowScanResult {
        let otherWindows: [WindowSnapshot]
        let ownNormalWindows: [WindowSnapshot]
    }

    private func scanOnScreenWindows() -> WindowScanResult {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return WindowScanResult(otherWindows: [], ownNormalWindows: [])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let shouldExcludeOwn = (excludedBundleID != nil)

        var otherWindows: [WindowSnapshot] = []
        var ownNormalWindows: [WindowSnapshot] = []

        for entry in infoList {
            guard
                let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0,
                let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: boundsDict),
                rect.width >= 24, rect.height >= 24
            else {
                continue
            }
            let title = entry[kCGWindowName as String] as? String
            let snapshot = WindowSnapshot(
                windowID: windowID,
                pid: pid,
                frame: GlobalScreenRect(rect),
                title: title
            )
            if pid == ownPID {
                if shouldExcludeOwn {
                    ownNormalWindows.append(snapshot)
                }
            } else {
                otherWindows.append(snapshot)
            }
        }

        return WindowScanResult(otherWindows: otherWindows, ownNormalWindows: ownNormalWindows)
    }
}
