import Carbon.HIToolbox
import Foundation
import BlinkCore

/// 全局快捷键注册错误。
public enum HotKeyError: Error, Sendable, LocalizedError {
    case installHandlerFailed(OSStatus)
    case registerFailed(OSStatus)
    case conflict(existingAction: HotKeyAction)
    case handlerNotFound(HotKeyAction)

    public var errorDescription: String? {
        switch self {
        case let .installHandlerFailed(status):
            "failed to install hotkey event handler (status: \(status))"
        case let .registerFailed(status):
            "failed to register hotkey, it may conflict with another app (status: \(status))"
        case let .conflict(existingAction):
            "hotkey conflicts with action \(existingAction.rawValue)"
        case let .handlerNotFound(action):
            "no registered handler found for action \(action.rawValue)"
        }
    }
}

/// 基于 Carbon RegisterEventHotKey 的轻量全局快捷键管理器，支持运行时重绑与冲突状态查询。
@MainActor
public final class HotKeyCenter: HotKeyRegistering {
    private static let signature: OSType = 0x4D4F_5341 // 'BLINK'

    private struct Registration {
        let id: UInt32
        let ref: EventHotKeyRef
        let descriptor: HotKeyDescriptor
        let handler: @MainActor @Sendable () -> Void
    }

    private var eventHandlerRef: EventHandlerRef?
    private var registrations: [HotKeyAction: Registration] = [:]
    private var actionByID: [UInt32: HotKeyAction] = [:]
    private var handlersByAction: [HotKeyAction: @MainActor @Sendable () -> Void] = [:]
    private var registrationErrors: [HotKeyAction: any Error] = [:]
    private var nextID: UInt32 = 1

    public init() {}

    public func register(
        action: HotKeyAction,
        descriptor: HotKeyDescriptor,
        handler: @escaping @MainActor @Sendable () -> Void
    ) throws {
        handlersByAction[action] = handler

        do {
            try installEventHandlerIfNeeded()
        } catch {
            registrationErrors[action] = error
            throw error
        }

        // 先检测是否与其他已注册动作冲突，避免在冲突时误卸载当前动作原本生效的快捷键。
        if let conflictingAction = registrations.first(where: { $0.key != action && $0.value.descriptor == descriptor })?.key {
            let error = HotKeyError.conflict(existingAction: conflictingAction)
            registrationErrors[action] = error
            BlinkLog.capture.warning("hotkey conflict for action \(action.rawValue): already bound to \(conflictingAction.rawValue)")
            throw error
        }

        // 若目标组合键与当前已注册完全一致，直接刷新回调并清除旧错误。
        if let existing = registrations[action], existing.descriptor == descriptor {
            registrations[action] = Registration(
                id: existing.id,
                ref: existing.ref,
                descriptor: descriptor,
                handler: handler
            )
            registrationErrors.removeValue(forKey: action)
            return
        }

        let previousDescriptor = registrations[action]?.descriptor
        unregisterKeepingHandler(action: action)

        let id = nextID
        nextID &+= 1

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            descriptor.keyCode,
            descriptor.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            // 新热键注册失败时尝试恢复旧热键，避免界面仍显示旧键却实际失效。
            if let previousDescriptor {
                restorePreviousHotKey(action: action, descriptor: previousDescriptor, handler: handler)
            }
            let error = HotKeyError.registerFailed(status)
            registrationErrors[action] = error
            BlinkLog.capture.error("failed to register hotkey \(descriptor.displayString) for \(action.rawValue): status \(status)")
            throw error
        }

        registrations[action] = Registration(
            id: id,
            ref: hotKeyRef,
            descriptor: descriptor,
            handler: handler
        )
        actionByID[id] = action
        registrationErrors.removeValue(forKey: action)
    }

    /// 仅注册动作回调而不立即绑定热键，供默认未启用的全局动作随时录制启用。
    public func setHandler(
        for action: HotKeyAction,
        handler: @escaping @MainActor @Sendable () -> Void
    ) {
        handlersByAction[action] = handler
    }

    /// 运行时重绑或清空（传 `nil` 停用）已有动作的快捷键，沿用之前注册的处理回调。
    public func rebind(action: HotKeyAction, to descriptor: HotKeyDescriptor?) throws {
        guard let descriptor else {
            unregisterKeepingHandler(action: action)
            registrationErrors.removeValue(forKey: action)
            return
        }
        guard let handler = handlersByAction[action] ?? registrations[action]?.handler else {
            let error = HotKeyError.handlerNotFound(action)
            registrationErrors[action] = error
            throw error
        }
        try register(action: action, descriptor: descriptor, handler: handler)
    }

    public func registeredDescriptor(for action: HotKeyAction) -> HotKeyDescriptor? {
        registrations[action]?.descriptor
    }

    public func registrationError(for action: HotKeyAction) -> (any Error)? {
        registrationErrors[action]
    }

    public func unregister(action: HotKeyAction) {
        unregisterKeepingHandler(action: action)
        handlersByAction.removeValue(forKey: action)
        registrationErrors.removeValue(forKey: action)
    }

    public func unregisterAll() {
        for (_, reg) in registrations {
            UnregisterEventHotKey(reg.ref)
        }
        registrations.removeAll()
        actionByID.removeAll()
        handlersByAction.removeAll()
        registrationErrors.removeAll()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func unregisterKeepingHandler(action: HotKeyAction) {
        guard let existing = registrations.removeValue(forKey: action) else { return }
        actionByID.removeValue(forKey: existing.id)
        UnregisterEventHotKey(existing.ref)
    }

    private func restorePreviousHotKey(
        action: HotKeyAction,
        descriptor: HotKeyDescriptor,
        handler: @escaping @MainActor @Sendable () -> Void
    ) {
        let id = nextID
        nextID &+= 1
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            descriptor.keyCode,
            descriptor.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else { return }
        registrations[action] = Registration(
            id: id,
            ref: hotKeyRef,
            descriptor: descriptor,
            handler: handler
        )
        actionByID[id] = action
    }

    private func installEventHandlerIfNeeded() throws {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == HotKeyCenter.signature else {
                return noErr
            }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
            let id = hotKeyID.id
            Task { @MainActor in
                center.dispatch(id: id)
            }
            return noErr
        }

        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            userData,
            &ref
        )
        guard status == noErr, let ref else {
            throw HotKeyError.installHandlerFailed(status)
        }
        eventHandlerRef = ref
    }

    private func dispatch(id: UInt32) {
        guard let action = actionByID[id], let reg = registrations[action] else { return }
        reg.handler()
    }
}
