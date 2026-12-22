import Carbon.HIToolbox
import Foundation

/// System-wide shortcuts. This older API needs no extra permission from the user.
@MainActor
enum Hotkeys {
    private static var actions: [UInt32: () -> Void] = [:]

    static func install(toggle: @escaping () -> Void, mark: @escaping () -> Void) {
        actions = [1: toggle, 2: mark]
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let number = id.id
            MainActor.assumeIsolated { Hotkeys.actions[number]?() }
            return noErr
        }, 1, &type, nil, nil)
        for (number, key) in [(UInt32(1), kVK_ANSI_R), (2, kVK_ANSI_M)] {
            var reference: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x5244_434B, id: number), GetApplicationEventTarget(), 0, &reference)
        }
    }
}
