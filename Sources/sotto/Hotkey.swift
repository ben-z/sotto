import AppKit
import Carbon
import SottoCore

extension Configuration {
    var shortcut: Shortcut {
        get { Shortcut(keyCode: hotkeyKeyCode, modifiers: hotkeyModifiers) }
        set {
            hotkeyKeyCode = newValue.keyCode
            hotkeyModifiers = newValue.modifiers
        }
    }
}

struct Shortcut: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32

    private static let modifierKeys: [(flag: NSEvent.ModifierFlags, mask: UInt32, symbol: String)] = [
        (.control, UInt32(controlKey), "⌃"), (.option, UInt32(optionKey), "⌥"),
        (.shift, UInt32(shiftKey), "⇧"), (.command, UInt32(cmdKey), "⌘")
    ]
    private static let keys: [UInt32: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G",
        6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E",
        15: "R", 16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P",
        37: "L", 38: "J", 40: "K", 45: "N", 46: "M", 49: "Space"
    ]

    static func capture(_ event: NSEvent) -> Shortcut? {
        let flags = event.modifierFlags
        guard !flags.intersection([.control, .option, .command]).isEmpty else { return nil }
        let modifiers = modifierKeys.reduce(UInt32(0)) { $0 | (flags.contains($1.flag) ? $1.mask : 0) }
        return Shortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers)
    }

    var displayName: String {
        let prefix = Self.modifierKeys.filter { modifiers & $0.mask != 0 }.map(\.symbol).joined()
        return prefix + (Self.keys[keyCode] ?? "Key \(keyCode)")
    }
}

@MainActor
final class Hotkey {
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: (Bool) -> Void

    func stop() {
        if let hotkey { UnregisterEventHotKey(hotkey) }; hotkey = nil
        if let handler { RemoveEventHandler(handler) }; handler = nil
    }

    init(_ shortcut: Shortcut, action: @escaping (Bool) -> Void) throws {
        self.action = action
        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            let instance = Unmanaged<Hotkey>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { instance.action(pressed) }
            return noErr
        }, 2, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { throw SottoError("Cannot install hotkey handler (OSStatus \(status)).") }
        let result = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, EventHotKeyID(signature: 0x5354544F, id: 1), GetApplicationEventTarget(), 0, &hotkey)
        guard result == noErr else {
            stop()
            throw SottoError("Hotkey unavailable or already registered (OSStatus \(result)). Change hotkeyKeyCode/hotkeyModifiers in config.json.")
        }
    }
}
