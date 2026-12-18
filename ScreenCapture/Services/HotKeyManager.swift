import Carbon.HIToolbox
import Foundation

private final class HotKeyRegistrationStorage: @unchecked Sendable {
    var eventHandler: EventHandlerRef?
    var hotKeys: [UInt32: EventHotKeyRef] = [:]

    deinit {
        hotKeys.values.forEach { UnregisterEventHotKey($0) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}

@MainActor
final class HotKeyManager {
    static weak var active: HotKeyManager?
    private let storage = HotKeyRegistrationStorage()
    private var actions: [UInt32: () -> Void] = [:]

    init() {
        HotKeyManager.active = self
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard status == noErr else { return status }
            let keyID = id.id
            Task { @MainActor in HotKeyManager.active?.actions[keyID]?() }
            return noErr
        }, 1, &spec, nil, &storage.eventHandler)
    }

    func unregisterAll() {
        storage.hotKeys.values.forEach { UnregisterEventHotKey($0) }
        storage.hotKeys.removeAll(); actions.removeAll()
    }

    func unregister(ids: ClosedRange<UInt32>) { ids.forEach(unregister(id:)) }

    func unregister(id: UInt32) {
        if let ref = storage.hotKeys.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions.removeValue(forKey: id)
    }

    @discardableResult
    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) -> Bool {
        unregister(id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x5343524E), id: id), GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        storage.hotKeys[id] = ref; actions[id] = action
        return true
    }
}
