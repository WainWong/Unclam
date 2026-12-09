import Carbon.HIToolbox
import Foundation

/// Registers a system-wide emergency restore shortcut (`⌃⌥⌘U`) via Carbon `RegisterEventHotKey`.
/// Requires ZERO Accessibility / Input Monitoring TCC permissions.
@MainActor
final class GlobalHotKeyManager {
    private static weak var activeInstance: GlobalHotKeyManager?

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: @MainActor () -> Void

    init(onTrigger: @escaping @MainActor () -> Void) {
        self.onTrigger = onTrigger
    }

    func registerDefaultEmergencyHotKey() {
        unregister()
        Self.activeInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.hotKeyCallback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return }

        // 'UCLM' signature, ID = 1, chord = Control + Option + Command + U (kVK_ANSI_U = 0x20)
        let hotKeyID = EventHotKeyID(signature: 0x5543_4C4D, id: 1)
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let keyCode = UInt32(kVK_ANSI_U)

        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if regStatus != noErr {
            hotKeyRef = nil
        }
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if Self.activeInstance === self {
            Self.activeInstance = nil
        }
    }

    private static let hotKeyCallback: EventHandlerUPP = { _, _, _ in
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                GlobalHotKeyManager.activeInstance?.onTrigger()
            }
        }
        return noErr
    }
}
