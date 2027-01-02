import AgentAppCore
import AppKit
import Carbon.HIToolbox

/// ⌃⌥Space from any app: work the Mac by voice, or stop. Carbon's hot keys are the
/// ones that need no permission and keep the keystroke from the app in front.
@MainActor
public final class GlobalShortcut {
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    public init(_ action: @escaping () -> Void) {
        self.action = action
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            guard let me else { return noErr }
            let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(me).takeUnretainedValue()
            MainActor.assumeIsolated { shortcut.action() }
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x534F_4C4F, id: 1),
                            GetApplicationEventTarget(), 0, &key)
    }
}
