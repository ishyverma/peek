import Carbon.HIToolbox
import Foundation

/// A system-wide hotkey with separate press and release callbacks, so one
/// key can mean "tap to type" and "hold to talk". Uses Carbon because it
/// needs no Accessibility permission and fires with no added latency.
final class HotKey {
    private static var handlerInstalled = false
    private static var registry: [UInt32: HotKey] = [:]
    private static var nextID: UInt32 = 1

    private var ref: EventHotKeyRef?
    private let id: UInt32
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?

    init(keyCode: UInt32, modifiers: UInt32) {
        id = HotKey.nextID
        HotKey.nextID += 1
        HotKey.installHandler()
        HotKey.registry[id] = self
        let hkID = EventHotKeyID(signature: OSType(0x5045_454B), id: id) // 'PEEK'
        RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        HotKey.registry[id] = nil
    }

    private static func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return noErr }
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard let key = HotKey.registry[hk.id] else { return noErr }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { key.onDown?() } else { key.onUp?() }
            return noErr
        }, types.count, &types, nil, nil)
    }
}
