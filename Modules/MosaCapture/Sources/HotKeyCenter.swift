import Carbon.HIToolbox
import Foundation
import MosaCore

/// 全局快捷键注册错误。
public enum HotKeyError: Error, Sendable {
    case installHandlerFailed(OSStatus)
    case registerFailed(OSStatus)
}

/// 基于 Carbon RegisterEventHotKey 的轻量全局快捷键管理器。
@MainActor
public final class HotKeyCenter: HotKeyRegistering {
    private static let signature: OSType = 0x4D4F_5341 // 'MOSA'

    private struct Registration {
        let id: UInt32
        let ref: EventHotKeyRef
        let handler: @MainActor @Sendable () -> Void
    }

    private var eventHandlerRef: EventHandlerRef?
    private var registrations: [HotKeyAction: Registration] = [:]
    private var actionByID: [UInt32: HotKeyAction] = [:]
    private var nextID: UInt32 = 1

    public init() {}

    public func register(
        action: HotKeyAction,
        descriptor: HotKeyDescriptor,
        handler: @escaping @MainActor @Sendable () -> Void
    ) throws {
        try installEventHandlerIfNeeded()
        unregister(action: action)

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
            throw HotKeyError.registerFailed(status)
        }

        registrations[action] = Registration(id: id, ref: hotKeyRef, handler: handler)
        actionByID[id] = action
    }

    public func unregister(action: HotKeyAction) {
        guard let existing = registrations.removeValue(forKey: action) else { return }
        actionByID.removeValue(forKey: existing.id)
        UnregisterEventHotKey(existing.ref)
    }

    public func unregisterAll() {
        for (_, reg) in registrations {
            UnregisterEventHotKey(reg.ref)
        }
        registrations.removeAll()
        actionByID.removeAll()

        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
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
