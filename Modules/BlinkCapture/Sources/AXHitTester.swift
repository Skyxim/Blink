import ApplicationServices
import CoreGraphics
import Foundation
import BlinkCore

/// 基于 Accessibility API 的窗口内 UI 元素吸附检测器。
/// 支持 50 ms 消息超时、30 Hz 节流以及从最内层元素向父级逐级扩大选区。
public actor AXHitTester: ElementHitTesting {
    /// 单次 AX 查询的跨进程消息超时（秒），默认 50 ms。
    private let messagingTimeoutSeconds: Float
    /// 节流最小间隔，默认 30 Hz（约 33.3 ms）。
    private let minQueryInterval: Duration
    /// 沿父链向上收集层级时的最大深度，防止异常进程形成环路。
    private let maxHierarchyDepth: Int

    private let clock = ContinuousClock()
    private var lastQueryTime: ContinuousClock.Instant?
    private var lastWindowID: CGWindowID?
    private var lastHierarchy: [GlobalScreenRect] = []

    public init(
        messagingTimeoutSeconds: Float = 0.05,
        minQueryInterval: Duration = .nanoseconds(33_333_333),
        maxHierarchyDepth: Int = 24
    ) {
        self.messagingTimeoutSeconds = messagingTimeoutSeconds
        self.minQueryInterval = minQueryInterval
        self.maxHierarchyDepth = maxHierarchyDepth
    }

    public func element(at point: GlobalScreenRect.Point, in window: WindowSnapshot) async -> GlobalScreenRect? {
        await elementHierarchy(at: point, in: window).first
    }

    public func elementHierarchy(at point: GlobalScreenRect.Point, in window: WindowSnapshot) async -> [GlobalScreenRect] {
        // 未授权辅助功能或命中自身进程时静默返回空结果，交由调用方回退到窗口级吸附。
        guard AXIsProcessTrusted() else {
            resetThrottleCache()
            return []
        }
        guard window.pid != ProcessInfo.processInfo.processIdentifier else {
            return []
        }

        let now = clock.now
        if let lastQueryTime,
           lastWindowID == window.windowID,
           lastQueryTime.duration(to: now) < minQueryInterval
        {
            return lastHierarchy
        }

        let hierarchy = queryHierarchy(at: point, in: window)
        lastQueryTime = now
        lastWindowID = window.windowID
        lastHierarchy = hierarchy
        return hierarchy
    }

    /// 清除节流缓存（例如切换会话或结束截屏时调用）。
    public func resetThrottleCache() {
        lastQueryTime = nil
        lastWindowID = nil
        lastHierarchy = []
    }

    // MARK: - AX 查询与层级收集

    private func queryHierarchy(at point: GlobalScreenRect.Point, in window: WindowSnapshot) -> [GlobalScreenRect] {
        let appElement = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeoutSeconds)

        var hitElement: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            appElement,
            Float(point.x),
            Float(point.y),
            &hitElement
        )
        guard status == .success, let startElement = hitElement else {
            return []
        }

        var results: [GlobalScreenRect] = []
        var current: AXUIElement? = startElement
        var depth = 0
        let windowBounds = window.frame.rect

        while let element = current, depth < maxHierarchyDepth {
            depth += 1
            AXUIElementSetMessagingTimeout(element, messagingTimeoutSeconds)

            if let role = copyRole(of: element), role == kAXApplicationRole {
                break
            }

            if let rawRect = copyFrame(of: element) {
                let clipped = rawRect.intersection(windowBounds)
                if !clipped.isNull,
                   clipped.width >= 2,
                   clipped.height >= 2
                {
                    let candidate = GlobalScreenRect(clipped)
                    if !isDuplicateRect(candidate, comparedTo: results.last) {
                        results.append(candidate)
                    }
                }
            }

            current = copyParent(of: element)
        }

        if !results.isEmpty, !isDuplicateRect(window.frame, comparedTo: results.last) {
            results.append(window.frame)
        }

        return results
    }

    private func copyRole(of element: AXUIElement) -> String? {
        var rawValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &rawValue)
        guard status == .success else { return nil }
        return rawValue as? String
    }

    private func copyParent(of element: AXUIElement) -> AXUIElement? {
        var rawValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &rawValue)
        guard status == .success, let value = rawValue, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func copyFrame(of element: AXUIElement) -> CGRect? {
        guard let origin = copyCGPoint(attribute: kAXPositionAttribute, of: element),
              let size = copyCGSize(attribute: kAXSizeAttribute, of: element),
              origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0
        else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private func copyCGPoint(attribute: String, of element: AXUIElement) -> CGPoint? {
        var rawValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue)
        guard status == .success, let value = rawValue, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func copyCGSize(attribute: String, of element: AXUIElement) -> CGSize? {
        var rawValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue)
        guard status == .success, let value = rawValue, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgSize else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    private func isDuplicateRect(_ lhs: GlobalScreenRect, comparedTo rhs: GlobalScreenRect?) -> Bool {
        guard let rhs else { return false }
        let tolerance: CGFloat = 1.0
        return abs(lhs.rect.minX - rhs.rect.minX) < tolerance
            && abs(lhs.rect.minY - rhs.rect.minY) < tolerance
            && abs(lhs.rect.width - rhs.rect.width) < tolerance
            && abs(lhs.rect.height - rhs.rect.height) < tolerance
    }
}
